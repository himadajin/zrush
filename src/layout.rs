//! Grid layout, highlight, and navigation engine for worker plan requests.
//!
//! Semantics: docs/internal/contracts/cli-protocol.md
//! "`plan` `ok` body (Render Plan Stream)", specifically "Display Row
//! Contents" (grouping/grid), "Offset Rules" (char-count vs display-width
//! split), "Highlights", and "Navigation". This
//! module owns grouping, the column-major grid, cell truncation/padding,
//! and every offset computed against the listing text; it does not know
//! about matching -- match spans (char offsets over a candidate's
//! match-text) are supplied by the caller and only get clipped/
//! repositioned here. The caller also supplies the producer-selected
//! layout style defined by the same contract.
//!
//! Mixing char counts and display widths is a recurring source of offset
//! bugs, which is why the contract spells out the split explicitly:
//! every char interval this module computes is a [`CharSpan`] over the
//! lossy-UTF-8 reading of the listing text, while cell padding/truncation
//! is always display width (unicode-width). The two are computed from the
//! same lossy decoding pass (`lossy_chars`) so they can never drift apart
//! here.

use std::borrow::Cow;
use std::ops::Range;

use unicode_width::UnicodeWidthChar;

use crate::record::{Batch, Candidate};
use crate::span::CharSpan;
use crate::wire::{Navigation as Nav, Role, Transition, Window};

/// Column cap and gutter width: Rust-internal constants, not part of the
/// protocol (cli-protocol.md "列数").
const MAX_COLS: usize = 8;
const GUTTER: usize = 2;

/// Producer-selected geometry (cli-protocol.md "Display Row Contents").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Style {
    Grid,
    History,
}

impl Style {
    pub fn max_cols(self) -> usize {
        match self {
            Style::Grid => MAX_COLS,
            Style::History => 1,
        }
    }

    fn bottom_up(self) -> bool {
        self == Style::History
    }
}

/// Layout options taken from one plan request (cli-protocol.md "Display Row Contents",
/// "Navigation").
#[derive(Debug, Clone, Copy)]
pub(crate) struct Options {
    pub row_budget: usize,
    pub width: usize,
    pub style: Style,
    pub offset: usize,
    pub selected: usize,
}

/// A computed highlight whose `span` is a char range over the full listing
/// text (rows joined by `\n`, no leading newline). The wire boundary converts
/// this end-exclusive range to its serialized form.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Highlight {
    pub role: Role,
    pub pos: usize,
    pub span: CharSpan,
}

/// The rendered plan: display rows plus, for each of the `P` selectable
/// positions (1-indexed; `positions[p - 1]` etc.), its source candidate,
/// cell range, and navigation entry.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Plan {
    /// L display rows (no trailing/embedded newline per row).
    pub rows: Vec<Vec<u8>>,
    pub window: Window,
    pub indicators: Vec<Vec<u8>>,
    /// H highlight entries.
    pub highlights: Vec<Highlight>,
    /// P entries: char range of the position's real (post-truncation,
    /// pre-padding) cell text within the listing text.
    pub cell_ranges: Vec<CharSpan>,
    /// P entries: navigation targets.
    pub nav: Vec<Nav>,
    /// P entries: index into the `candidates` slice passed to `build`,
    /// for plan.rs's insertion-text lookup.
    pub positions: Vec<usize>,
}

/// Display text and the char offsets that belong to the source candidate.
///
/// `text` is already composed and normalized. `number_range` is
/// the optional history-number span inside that text. `match_offset` is
/// `Some(offset)` when the text contains match-text and match highlights are
/// allowed, and `None` when a display-text (`d`) value replaced match-text.
#[derive(Debug, Clone, PartialEq, Eq)]
struct CellSource {
    text: Vec<u8>,
    number_range: Option<CharSpan>,
    match_offset: Option<usize>,
}

/// One group in first-occurrence order. Members are candidate indexes in
/// rank order, not visual scan order.
struct Group<'a> {
    key: &'a [u8],
    heading: &'a [u8],
    members: Vec<usize>,
    max_width: usize,
}

/// Group geometry associated with one logical position.
#[derive(Debug, Clone, Copy)]
struct GroupBounds {
    start: usize,
    end: usize,
    grows: usize,
}

#[derive(Debug, Clone, Copy)]
struct HeadingMark {
    row: usize,
    len: usize,
}

#[derive(Debug, Clone, Copy)]
struct CellMark {
    row: usize,
    in_row_start: usize,
    content_chars: usize,
    candidate: usize,
    pos: usize,
}

/// The output of the grid phase. Offsets cannot be finalized until all row
/// lengths are known, so this state keeps the local marks needed by the
/// offset phase instead of passing parallel vectors between phases.
#[derive(Debug, Default)]
struct GridState {
    rows: Vec<Vec<u8>>,
    row_lens: Vec<usize>,
    heading_marks: Vec<HeadingMark>,
    cell_marks: Vec<CellMark>,
    group_bounds: Vec<GroupBounds>,
    positions: Vec<usize>,
}

#[derive(Debug)]
struct OffsetState {
    highlights: Vec<Highlight>,
    cell_ranges: Vec<CharSpan>,
}

/// cli-protocol.md "Display Row Contents".
fn compose_cell_sources(candidates: &[Candidate<'_>]) -> Vec<CellSource> {
    let number_width = candidates
        .iter()
        .filter_map(|candidate| candidate.n.map(<[u8]>::len))
        .max()
        .map(|width| width.max(5));

    candidates
        .iter()
        .map(|candidate| {
            let base = normalize_control_bytes(candidate.d.unwrap_or(candidate.match_text()));
            let matchable = candidate.d.is_none();
            let Some(number) = candidate.n else {
                return CellSource {
                    text: base.into_owned(),
                    number_range: None,
                    match_offset: matchable.then_some(0),
                };
            };

            let width = number_width.expect("a numbered candidate establishes number width");
            let padding = width - number.len();
            let mut text = Vec::with_capacity(width + 2 + base.len());
            text.resize(padding, b' ');
            text.extend_from_slice(number);
            text.extend_from_slice(b"  ");
            text.extend_from_slice(&base);

            CellSource {
                text,
                number_range: Some(CharSpan::new(padding, padding + number.len())),
                match_offset: matchable.then_some(width + 2),
            }
        })
        .collect()
}

fn group_candidates<'candidate, 'batch>(
    candidates: &[Candidate<'candidate>],
    batches: &[Batch<'batch>],
    sources: &[CellSource],
) -> Vec<Group<'batch>> {
    let mut groups: Vec<Group<'batch>> = Vec::new();
    let mut group_index: std::collections::HashMap<&[u8], usize> = std::collections::HashMap::new();
    for (idx, cand) in candidates.iter().enumerate() {
        let batch = &batches[cand.batch];
        let key = group_key(batch);
        if let Some(&group) = group_index.get(key) {
            groups[group].members.push(idx);
            groups[group].max_width = groups[group]
                .max_width
                .max(display_width(&sources[idx].text));
        } else {
            let heading = if key.is_empty() {
                &b""[..]
            } else {
                heading_text(batch)
            };
            group_index.insert(key, groups.len());
            groups.push(Group {
                key,
                heading,
                members: vec![idx],
                max_width: display_width(&sources[idx].text),
            });
        }
    }
    groups
}

#[derive(Debug)]
struct GroupGeometry {
    group: usize,
    first: usize,
    show_heading: bool,
    cols: usize,
    rows: usize,
    count: usize,
    width: usize,
}

fn window_geometry(
    groups: &[Group<'_>],
    row_budget: usize,
    width: usize,
    style: Style,
    mut offset: usize,
) -> Vec<GroupGeometry> {
    let mut placed = Vec::new();
    let mut remaining = row_budget;
    for (group_idx, group) in groups.iter().enumerate() {
        if offset >= group.members.len() {
            offset -= group.members.len();
            continue;
        }
        if remaining == 0 {
            break;
        }
        let wants_heading = !group.key.is_empty();
        let show_heading = if !wants_heading {
            false
        } else if remaining >= 2 {
            true
        } else if placed.is_empty() {
            false
        } else {
            break;
        };
        let gmaxw = group_gmaxw(width, group.max_width);
        let (cols, rows, count) = grid_dims(
            gmaxw,
            width,
            group.members.len() - offset,
            remaining - usize::from(show_heading),
            style.max_cols(),
        );
        placed.push(GroupGeometry {
            group: group_idx,
            first: offset,
            show_heading,
            cols,
            rows,
            count,
            width: gmaxw,
        });
        remaining -= rows + usize::from(show_heading);
        offset = 0;
    }
    placed
}

/// behavior.md "Display" and "Selection and Keybindings".
pub(crate) fn build(
    candidates: &[Candidate<'_>],
    batches: &[Batch<'_>],
    options: Options,
    match_spans: impl FnMut(usize) -> Vec<CharSpan>,
) -> Plan {
    let total = candidates.len();
    if total == 0 || options.row_budget == 0 {
        return Plan::default();
    }

    let history = options.style == Style::History;
    let (groups, mut sources) = if history {
        // Width cannot affect how many rows a history window holds.
        (
            vec![Group {
                key: b"",
                heading: b"",
                members: (0..total).collect(),
                max_width: 1,
            }],
            Vec::new(),
        )
    } else {
        let sources = compose_cell_sources(candidates);
        (group_candidates(candidates, batches, &sources), sources)
    };
    let geometry =
        |budget, offset| window_geometry(&groups, budget, options.width, options.style, offset);
    let visible_count =
        |groups: &[GroupGeometry]| groups.iter().map(|group| group.count).sum::<usize>();
    let first = geometry(options.row_budget, 0);
    let overflow = visible_count(&first) < total;
    let show_indicator = !history && overflow && options.row_budget > 1;
    let budget = options.row_budget - usize::from(show_indicator);
    let selected = options.selected.min(total);
    let (offset, mut placed) = if !overflow {
        (0, first)
    } else {
        let last_start = if history {
            total.saturating_sub(budget)
        } else {
            total - 1
        };
        let start = options
            .offset
            .min(selected.saturating_sub(1))
            .min(last_start);
        let end = |offset| offset + visible_count(&geometry(budget, offset));
        let offset = window_start(start, selected, end);
        (offset, geometry(budget, offset))
    };
    let count = visible_count(&placed);
    let source_start = if history {
        sources = compose_cell_sources(&candidates[offset..offset + count]);
        let max_width = sources
            .iter()
            .map(|cell| display_width(&cell.text))
            .max()
            .unwrap_or(0);
        placed[0].width = group_gmaxw(options.width, max_width);
        offset
    } else {
        0
    };
    let source = |index: usize| &sources[index - source_start];
    let grid = render_grid(&groups, placed, source, options.width, options.style);
    let offsets = compute_offsets(source, match_spans, &grid);
    let window = Window {
        offset,
        total,
        selected: selected.saturating_sub(offset),
    };
    let nav = build_navigation(&grid.group_bounds, window, options.style);
    let mut plan = Plan {
        rows: grid.rows,
        highlights: offsets.highlights,
        cell_ranges: offsets.cell_ranges,
        nav,
        positions: grid.positions,
        window,
        indicators: Vec::new(),
    };
    if show_indicator {
        plan.indicators = std::iter::once(Vec::new())
            .chain((1..=count).map(|p| {
                let text = format!("{}/{total}", offset + p);
                truncate_to_width(text.as_bytes(), options.width).0.to_vec()
            }))
            .collect();
        plan.rows.push(plan.indicators[window.selected].clone());
    }
    plan
}

fn window_start(start: usize, selected: usize, end: impl Fn(usize) -> usize) -> usize {
    if selected <= end(start) {
        return start;
    }
    let mut lo = start + 1;
    let mut hi = selected - 1;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if end(mid) >= selected {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    lo
}

fn render_grid<'a>(
    groups: &[Group<'_>],
    placed: Vec<GroupGeometry>,
    source: impl Fn(usize) -> &'a CellSource,
    width: usize,
    style: Style,
) -> GridState {
    let mut grid = GridState::default();
    for geometry in placed {
        let group = &groups[geometry.group];
        let show_heading = geometry.show_heading;
        let (cols, grows, gcount, gmaxw) =
            (geometry.cols, geometry.rows, geometry.count, geometry.width);
        if show_heading {
            let heading = normalize_control_bytes(group.heading);
            // Same truncation rule as cells: keep the maximal original-byte
            // prefix whose lossy display width fits `width`.
            let (content, _w, chars) = truncate_to_width(&heading, width);
            let row = grid.rows.len();
            grid.rows.push(content.to_vec());
            grid.row_lens.push(chars);
            grid.heading_marks.push(HeadingMark { row, len: chars });
        }

        let start_pos = grid.positions.len() + 1;
        let members_shown = &group.members[geometry.first..geometry.first + gcount];
        // Positions are assigned in rank order once, before visual row/col
        // scanning. The scan order is (a,c,e,b,d) for a 3-column, 2-row
        // ragged grid, so assigning positions inside the scan would corrupt
        // insertion lookup and every position-indexed output.
        grid.positions.extend_from_slice(members_shown);
        for visual_row in 0..grows {
            let r = if style.bottom_up() {
                grows - visual_row
            } else {
                visual_row + 1
            };
            let mut row_bytes: Vec<u8> = Vec::new();
            let mut in_row = 0usize;
            for c in 1..=cols {
                let p_local = (c - 1) * grows + r;
                if p_local > gcount {
                    break; // column-major fill: later columns are empty too
                }
                if c > 1 {
                    row_bytes.extend_from_slice(b"  ");
                    in_row += GUTTER;
                }
                let cell_start = in_row;
                let candidate = members_shown[p_local - 1];
                let source = source(candidate);
                let (content, cwidth, cchars) = truncate_to_width(&source.text, gmaxw);
                row_bytes.extend_from_slice(content);
                let pad = gmaxw - cwidth;
                row_bytes.resize(row_bytes.len() + pad, b' ');
                in_row += cchars + pad;
                let pos = start_pos + p_local - 1;
                grid.cell_marks.push(CellMark {
                    row: grid.rows.len(),
                    in_row_start: cell_start,
                    content_chars: cchars,
                    candidate,
                    pos,
                });
            }
            grid.row_lens.push(in_row);
            grid.rows.push(row_bytes);
        }
        let end_pos = grid.positions.len();
        for _ in start_pos..=end_pos {
            grid.group_bounds.push(GroupBounds {
                start: start_pos,
                end: end_pos,
                grows,
            });
        }
    }

    grid
}

/// Resolve row-relative marks into listing-wide char ranges and highlights.
/// The row starts are intentionally calculated only after grid construction,
/// because offsets span the concatenated listing rather than one row.
fn compute_offsets<'a>(
    source: impl Fn(usize) -> &'a CellSource,
    mut match_spans: impl FnMut(usize) -> Vec<CharSpan>,
    grid: &GridState,
) -> OffsetState {
    let row_starts = row_starts(&grid.row_lens);
    let mut highlights = Vec::new();
    for heading in &grid.heading_marks {
        if heading.len > 0 {
            highlights.push(Highlight {
                role: Role::Heading,
                pos: 0,
                span: CharSpan::new(
                    row_starts[heading.row],
                    row_starts[heading.row] + heading.len,
                ),
            });
        }
    }

    let mut cell_ranges = vec![CharSpan::default(); grid.positions.len()];
    for cell in &grid.cell_marks {
        let start = row_starts[cell.row] + cell.in_row_start;
        cell_ranges[cell.pos - 1] = CharSpan::new(start, start + cell.content_chars);
        let source = source(cell.candidate);
        if let Some(number) = source.number_range {
            let span = number.clip(cell.content_chars).shift(start);
            if !span.is_empty() {
                highlights.push(Highlight {
                    role: Role::HistoryNumber,
                    pos: cell.pos,
                    span,
                });
            }
        }
        if let Some(match_offset) = source.match_offset {
            let visible_match_chars = cell.content_chars.saturating_sub(match_offset);
            for candidate_span in match_spans(cell.candidate) {
                let span = candidate_span
                    .clip(visible_match_chars)
                    .shift(start + match_offset);
                if !span.is_empty() {
                    highlights.push(Highlight {
                        role: Role::Match,
                        pos: cell.pos,
                        span,
                    });
                }
            }
        }
    }

    OffsetState {
        highlights,
        cell_ranges,
    }
}

fn row_starts(row_lens: &[usize]) -> Vec<usize> {
    let mut starts = Vec::with_capacity(row_lens.len());
    let mut acc = 0usize;
    for &len in row_lens {
        starts.push(acc);
        acc += len + 1; // +1 for the `\n` joining this row to the next
    }
    starts
}

/// Build position-indexed navigation from the bounds produced by the grid
/// phase. Each position owns one complete, typed group-bound record.
fn build_navigation(bounds: &[GroupBounds], window: Window, style: Style) -> Vec<Nav> {
    let positions = bounds.len();
    let end = window.offset + positions;
    let history = style == Style::History;
    bounds
        .iter()
        .enumerate()
        .map(|(idx, group)| {
            let pos = idx + 1;
            let next = if pos < positions {
                Transition::Select(pos + 1)
            } else if end < window.total {
                Transition::Replan(end + 1)
            } else {
                Transition::Select(pos)
            };
            let prev = if pos > 1 {
                Transition::Select(pos - 1)
            } else if window.offset > 0 {
                Transition::Replan(window.offset)
            } else if history {
                Transition::Close
            } else {
                Transition::Deselect
            };
            let left = if history && window.offset > 0 {
                Transition::Replan(1)
            } else {
                Transition::Select(group.start.max(pos.saturating_sub(group.grows)))
            };
            let right = Transition::Select(group.end.min(pos + group.grows));
            Nav {
                next,
                prev,
                left,
                right,
            }
        })
        .collect()
}

/// Group key resolution (cli-protocol.md "グループ分割"): `J` takes
/// priority over `X`; `J == "-default-"` (compsys's default group name)
/// reads as no key. Empty key means "no group / no heading".
fn group_key<'a>(batch: &Batch<'a>) -> &'a [u8] {
    if !batch.j.is_empty() {
        if batch.j == b"-default-" {
            b""
        } else {
            batch.j
        }
    } else {
        batch.x
    }
}

/// Heading text resolution (cli-protocol.md "見出しテキスト"): the
/// opposite priority from `group_key` -- `X` first, falling back to `J`.
/// Only meaningful when the group's key (from the same batch) is
/// non-empty; callers must not call this for an empty-key group.
fn heading_text<'a>(batch: &Batch<'a>) -> &'a [u8] {
    if !batch.x.is_empty() {
        batch.x
    } else {
        batch.j
    }
}

/// `gmaxw` per the contract's "max(1, min(width, ...))" formula, given
/// the (already width-unbounded) max member display width.
fn group_gmaxw(width: usize, max_member_width: usize) -> usize {
    max_member_width.min(width).max(1)
}

/// Grid dimensions for one group (cli-protocol.md "列数"/"行数"):
/// `cols = clamp(floor((width+2)/(gmaxw+2)), 1, max_cols)`,
/// `grows = ceil(members/cols)` clamped to the row budget,
/// `gcount = min(cols*grows, members)`,
/// then `cols` is recompressed to `ceil(gcount/grows)` so a shrunken
/// `grows` never leaves trailing empty columns.
///
/// Preconditions (upheld by `build`'s budget bookkeeping, not re-checked
/// here): `members >= 1` and `budget >= 1` -- a zero budget must never
/// reach this function (it means the group is dropped before grid math).
fn grid_dims(
    gmaxw: usize,
    width: usize,
    members: usize,
    budget: usize,
    max_cols: usize,
) -> (usize, usize, usize) {
    // Saturating: `width`/`gmaxw` come from caller-controlled CLI args
    // and candidate byte lengths respectively, so `+2` must not wrap at
    // usize::MAX (a wrap would corrupt the column count silently instead
    // of just saturating to a large-but-sane value).
    let cols = (width.saturating_add(2) / gmaxw.saturating_add(2)).clamp(1, max_cols.max(1));
    let grows = members.div_ceil(cols).min(budget);
    let gcount = cols.saturating_mul(grows).min(members);
    let cols = gcount.div_ceil(grows);
    (cols, grows, gcount)
}

/// Replace every C0 control byte and DEL with a space (cli-protocol.md
/// "制御バイト→スペース正規化"), applied to both candidate cell text and
/// heading text. One byte maps to one byte, so char offsets computed on
/// the original text stay valid. Zero-copy when there is nothing to
/// replace.
fn normalize_control_bytes(bytes: &[u8]) -> Cow<'_, [u8]> {
    if bytes.iter().any(|&b| is_control_byte(b)) {
        Cow::Owned(
            bytes
                .iter()
                .map(|&b| if is_control_byte(b) { b' ' } else { b })
                .collect(),
        )
    } else {
        Cow::Borrowed(bytes)
    }
}

fn is_control_byte(byte: u8) -> bool {
    byte < 0x20 || byte == 0x7f
}

/// Lossy-UTF-8 reading of `bytes` as `(char, source byte range)` pairs,
/// reproducing `String::from_utf8_lossy`'s maximal-subpart substitution
/// exactly (each invalid maximal subsequence becomes one `U+FFFD`) so
/// that byte offsets derived from it are valid `String::from_utf8_lossy`
/// char-boundary cuts. matching.rs's span offsets are indices into this
/// same standard lossy decoding, so no extra alignment is needed here.
///
/// O(n) overall: `str::from_utf8` is called once per maximal valid/
/// invalid run (not once per character -- a naive per-char
/// `from_utf8(rest)` call re-validates the whole remainder every step,
/// which is O(n^2) on long inputs; audit measurement: 383ms at 200KB).
/// Once a run validates, its chars are popped off the front of the
/// already-known-good `&str` in O(1) each via `chars().next()`.
fn lossy_chars(bytes: &[u8]) -> LossyChars<'_> {
    LossyChars {
        rest: bytes,
        rest_offset: 0,
        valid: "",
        valid_offset: 0,
    }
}

struct LossyChars<'a> {
    /// Bytes not yet scanned for validity.
    rest: &'a [u8],
    /// Absolute offset (into the original input) of `rest`'s first byte.
    rest_offset: usize,
    /// A validated run not yet fully consumed; chars are popped from its
    /// front without re-validating.
    valid: &'a str,
    /// Absolute offset of `valid`'s first byte.
    valid_offset: usize,
}

impl Iterator for LossyChars<'_> {
    type Item = (char, Range<usize>);

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            if let Some(c) = self.valid.chars().next() {
                let len = c.len_utf8();
                let start = self.valid_offset;
                self.valid = &self.valid[len..];
                self.valid_offset += len;
                return Some((c, start..start + len));
            }
            if self.rest.is_empty() {
                return None;
            }
            // `valid` exhausted: scan `rest` once for the next maximal
            // valid run, or -- if it starts with invalid bytes -- consume
            // one maximal invalid subsequence as a single U+FFFD.
            match std::str::from_utf8(self.rest) {
                Ok(s) => {
                    self.valid = s;
                    self.valid_offset = self.rest_offset;
                    self.rest_offset += self.rest.len();
                    self.rest = &[];
                }
                Err(e) if e.valid_up_to() > 0 => {
                    let (good, bad) = self.rest.split_at(e.valid_up_to());
                    self.valid = std::str::from_utf8(good).unwrap();
                    self.valid_offset = self.rest_offset;
                    self.rest_offset += good.len();
                    self.rest = bad;
                }
                // Invalid subsequence right at the start: `error_len()`
                // bytes (or the whole remainder, if merely incomplete)
                // become one U+FFFD, matching from_utf8_lossy's
                // maximal-subpart rule.
                Err(e) => {
                    let bad_len = e.error_len().unwrap_or(self.rest.len());
                    let start = self.rest_offset;
                    self.rest = &self.rest[bad_len..];
                    self.rest_offset += bad_len;
                    return Some(('\u{FFFD}', start..start + bad_len));
                }
            }
        }
    }
}

/// Full lossy display width of `bytes` (no truncation). Callers pass
/// control-byte-normalized text, so the width-less control chars that
/// `UnicodeWidthChar::width` reports as `None` (counted 0 here) are only
/// reachable through non-ASCII sequences.
fn display_width(bytes: &[u8]) -> usize {
    lossy_chars(bytes)
        .map(|(c, _)| UnicodeWidthChar::width(c).unwrap_or(0))
        .sum()
}

/// Truncate `bytes` to the maximal original-byte prefix whose lossy
/// display width fits `budget` (cli-protocol.md "切り詰め"). Returns
/// `(prefix, prefix's display width, prefix's char count)`; the returned
/// slice is always a subslice of `bytes` (no re-encoding).
fn truncate_to_width(bytes: &[u8], budget: usize) -> (&[u8], usize, usize) {
    let mut width = 0usize;
    let mut chars = 0usize;
    let mut cut = 0usize;
    for (c, range) in lossy_chars(bytes) {
        let w = UnicodeWidthChar::width(c).unwrap_or(0);
        if width + w > budget {
            break;
        }
        width += w;
        chars += 1;
        cut = range.end;
    }
    (&bytes[..cut], width, chars)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Most layout unit tests exercise the completion grid. Keep their call
    // sites focused on the behavior under test while production callers pass
    // the style explicitly.
    fn build(
        candidates: &[Candidate<'_>],
        batches: &[Batch<'_>],
        spans: &[Vec<CharSpan>],
        row_budget: usize,
        width: usize,
    ) -> Plan {
        super::build(
            candidates,
            batches,
            Options {
                row_budget,
                width,
                style: Style::Grid,
                offset: 0,
                selected: 0,
            },
            |idx| spans.get(idx).cloned().unwrap_or_default(),
        )
    }

    fn grid_dims(
        gmaxw: usize,
        width: usize,
        members: usize,
        budget: usize,
    ) -> (usize, usize, usize) {
        super::grid_dims(gmaxw, width, members, budget, MAX_COLS)
    }

    fn cand<'a>(
        w: &'a [u8],
        m: Option<&'a [u8]>,
        d: Option<&'a [u8]>,
        batch: usize,
    ) -> Candidate<'a> {
        Candidate {
            w,
            m,
            d,
            n: None,
            batch,
        }
    }

    fn history_cand<'a>(w: &'a [u8], n: &'a [u8]) -> Candidate<'a> {
        Candidate {
            w,
            m: None,
            d: None,
            n: Some(n),
            batch: 0,
        }
    }

    fn batch(j: &'static [u8], x: &'static [u8]) -> Batch<'static> {
        Batch {
            j,
            x,
            ..Batch::default()
        }
    }

    // ---- pure formula tests (pin the contract's arithmetic directly) ----

    #[test]
    fn grid_dims_basic_formula() {
        // width=20, gmaxw=4: cols = floor(22/6) = 3.
        assert_eq!(grid_dims(4, 20, 9, 100), (3, 3, 9));
        // members < capacity: grows shrinks via ceil, cols recompresses
        // so no empty trailing columns (2 members, cap would be 3 cols).
        assert_eq!(grid_dims(4, 20, 2, 100), (2, 1, 2));
    }

    #[test]
    fn grid_dims_clamps_cols_to_eight() {
        // Tiny cells, huge width: floor((100+2)/(1+2)) = 34, clamped to 8.
        assert_eq!(grid_dims(1, 100, 64, 100), (8, 8, 64));
    }

    #[test]
    fn grid_dims_row_budget_clamps_grows_and_gcount() {
        // width=10, gmaxw=4: cols = floor(12/6) = 2 capacity, but only 1
        // row of budget: grows=1, gcount = min(2*1, 10) = 2, cols
        // recompresses to ceil(2/1)=2.
        assert_eq!(grid_dims(4, 10, 10, 1), (2, 1, 2));
    }

    #[test]
    fn grid_dims_single_wide_candidate_forces_single_column() {
        // gmaxw already clamped to width elsewhere; here gmaxw==width
        // directly forces cols=1 (floor((w+2)/(w+2))=1).
        assert_eq!(grid_dims(20, 20, 1, 100), (1, 1, 1));
    }

    #[test]
    fn grid_dims_does_not_overflow_at_usize_max() {
        // width/gmaxw at usize::MAX must saturate the `+2`, not wrap
        // around to a tiny (or panicking, in debug builds) value.
        let (cols, grows, gcount) = grid_dims(usize::MAX, usize::MAX, 5, 100);
        assert_eq!((cols, grows, gcount), (1, 5, 5));
    }

    fn spans_none(n: usize) -> Vec<Vec<CharSpan>> {
        vec![Vec::new(); n]
    }

    /// A `[start, end)` char range, the shape every offset in a plan has.
    fn span(start: usize, end: usize) -> CharSpan {
        CharSpan::new(start, end)
    }

    // ---- grouping ----

    #[test]
    fn default_default_group_name_has_no_key_or_heading() {
        let batches = [batch(b"-default-", b"")];
        let cands = [cand(b"git", None, None, 0), cand(b"grep", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(2), 10, 40);
        assert_eq!(plan.rows.len(), 1); // single row, no heading row
        assert!(plan.highlights.iter().all(|h| h.role != Role::Heading));
    }

    #[test]
    fn empty_group_key_candidates_form_one_headingless_bucket() {
        // batch0: no J/X (ungrouped); batch1: named group "cmds"/"Cmds";
        // interleaved in rank order to exercise first-occurrence bucketing.
        let batches = [batch(b"", b""), batch(b"cmds", b"Cmds")];
        let cands = [
            cand(b"a", None, None, 0), // ungrouped, establishes the bucket
            cand(b"b", None, None, 1), // group "cmds"
            cand(b"c", None, None, 0), // ungrouped again, joins first bucket
        ];
        let plan = build(&cands, &batches, &spans_none(3), 10, 40);
        // 1 headed group (2 rows: heading+1) + 1 headingless row = 3 rows.
        assert_eq!(plan.rows.len(), 3);
        let headings: Vec<_> = plan
            .highlights
            .iter()
            .filter(|h| h.role == Role::Heading)
            .collect();
        assert_eq!(headings.len(), 1);
    }

    #[test]
    fn heading_prefers_x_falls_back_to_j() {
        let batches = [batch(b"g1", b""), batch(b"", b"Heading Text")];
        let cands = [cand(b"a", None, None, 0), cand(b"b", None, None, 1)];
        let plan = build(&cands, &batches, &spans_none(2), 10, 40);
        // group 0: heading = J ("g1"); group 1: heading = X ("Heading Text").
        assert_eq!(plan.rows[0], b"g1");
        // rows: [heading g1, row a, heading "Heading Text", row b]
        assert_eq!(plan.rows[2], b"Heading Text");
    }

    #[test]
    fn heading_wider_than_width_is_truncated_on_a_wide_char_boundary() {
        // 7 CJK chars, display width 14 (2 per char); width budget 5
        // only fits 2 full chars (width 4) -- the 3rd would overflow to 6.
        let heading = "見出しテキスト";
        let batches = [batch(b"g", heading.as_bytes())];
        let cands = [cand(b"x", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 5);
        let want: String = heading.chars().take(2).collect();
        assert_eq!(plan.rows[0], want.as_bytes());
        let h = plan
            .highlights
            .iter()
            .find(|h| h.role == Role::Heading)
            .unwrap();
        // Offset is char count (2), not display width (4) -- same
        // char/width split as cell offsets.
        assert_eq!(h.span, span(0, 2));
    }

    // ---- budget: heading omission and group drop ----

    #[test]
    fn first_group_omits_heading_when_budget_is_one() {
        let batches = [batch(b"g1", b"")];
        let cands = [cand(b"a", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 1, 40);
        assert_eq!(plan.rows.len(), 1); // heading dropped, candidate kept
        assert_eq!(plan.rows[0], b"a");
        assert!(plan.highlights.iter().all(|h| h.role != Role::Heading));
    }

    #[test]
    fn later_group_is_dropped_wholesale_when_budget_insufficient() {
        let batches = [batch(b"g1", b""), batch(b"g2", b"")];
        let cands = [cand(b"a", None, None, 0), cand(b"b", None, None, 1)];
        // budget 2: group 1 takes heading(1)+row(1) = 2, leaving 0 for
        // group 2 (which would need 2 for its own heading).
        let plan = build(&cands, &batches, &spans_none(2), 2, 40);
        assert_eq!(plan.rows.len(), 2);
        assert_eq!(plan.positions, vec![0]);
    }

    #[test]
    fn row_budget_truncates_mid_group() {
        // One group, 5 members, only 2 rows of budget and a wide-enough
        // width to keep everything in a single column (grows-limited).
        let batches = [batch(b"", b"")];
        let cands: Vec<Candidate<'_>> = (0..5).map(|_| cand(b"x", None, None, 0)).collect();
        let sources = compose_cell_sources(&cands);
        let groups = group_candidates(&cands, &batches, &sources);
        let placed = window_geometry(&groups, 2, 3, Style::Grid, 0);
        assert_eq!(placed[0].count, 2);
    }

    // ---- offsets: char count vs display width ----

    #[test]
    fn cjk_cell_padding_uses_width_offsets_use_chars() {
        // "日本語" = 3 chars, display width 6 (each CJK char is width 2).
        let batches = [batch(b"", b"")];
        let cands = [
            cand("日本語".as_bytes(), None, None, 0),
            cand(b"ab", None, None, 0),
        ];
        let plan = build(&cands, &batches, &spans_none(2), 10, 8);
        // Single column (gmaxw = max(6, 2) = 6; cols = floor(10/8) = 1),
        // two rows, no gutter.
        assert_eq!(plan.rows.len(), 2);
        // Row 0: "日本語" padded to width 6 -> no padding needed (already 6).
        assert_eq!(plan.rows[0], "日本語".as_bytes());
        // Row 1: "ab" padded to width 6 -> "ab" + 4 spaces.
        assert_eq!(plan.rows[1], b"ab    ");
        // Cell range length is CHAR count (3), not display width (6).
        assert_eq!(plan.cell_ranges[0], span(0, 3));
        // Row 1 starts after "日本語" (3 chars) + 1 newline = char offset 4.
        assert_eq!(plan.cell_ranges[1], span(4, 6));
    }

    #[test]
    fn heading_plus_multi_column_cjk_offsets() {
        // 4 single-char CJK candidates (width 2 each), width=6 -> gmaxw=2,
        // cols=floor(8/4)=2, grows=ceil(4/2)=2: a 2x2 grid with a heading,
        // combining both offset-tricky dimensions (heading row + CJK
        // char/width split) in one grid.
        let batches = [batch(b"g", b"Grp")];
        let cands = [
            cand("日".as_bytes(), None, None, 0),
            cand("本".as_bytes(), None, None, 0),
            cand("語".as_bytes(), None, None, 0),
            cand("字".as_bytes(), None, None, 0),
        ];
        let plan = build(&cands, &batches, &spans_none(4), 10, 6);
        // Column-major: col1=[日,本], col2=[語,字].
        assert_eq!(
            plan.rows,
            vec![
                "Grp".as_bytes().to_vec(),
                "日  語".as_bytes().to_vec(),
                "本  字".as_bytes().to_vec()
            ]
        );
        assert_eq!(plan.positions, vec![0, 1, 2, 3]); // 日,本,語,字 in rank order
        // char offsets: "Grp" (3 chars) + \n -> row2 at 4; row2 "日  語"
        // is 4 chars + \n -> row3 at 9.
        assert_eq!(
            plan.cell_ranges,
            vec![
                span(4, 5),   // 日: row2, col1
                span(9, 10),  // 本: row3, col1
                span(7, 8),   // 語: row2, col2 (after "日  ")
                span(12, 13), // 字: row3, col2 (after "本  ")
            ]
        );
    }

    #[test]
    fn duplicate_candidates_are_retained_not_deduplicated() {
        // cli-protocol.md "重複候補...除去せずそのまま送ってよい...Rust
        // も重複除去しない": two byte-identical candidates must still
        // occupy two distinct positions.
        let batches = [batch(b"", b"")];
        let cands = [cand(b"git", None, None, 0), cand(b"git", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(2), 10, 40);
        assert_eq!(plan.positions, vec![0, 1]);
        assert_eq!(plan.cell_ranges.len(), 2);
        assert_ne!(plan.cell_ranges[0], plan.cell_ranges[1]); // distinct cells, same text
    }

    #[test]
    fn invalid_utf8_does_not_panic_and_stays_byte_exact() {
        let batches = [batch(b"", b"")];
        let raw: &[u8] = b"ca\xFFt"; // \xFF is not valid UTF-8 continuation
        let cands = [cand(raw, None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 40);
        // No truncation needed at width 40: the whole raw byte string
        // survives untouched (never re-encoded to U+FFFD bytes).
        assert_eq!(plan.rows[0], raw);
    }

    #[test]
    fn invalid_utf8_truncation_cuts_on_lossy_char_boundaries() {
        let batches = [batch(b"", b"")];
        // "a" + invalid byte (lossy: 1 char, width 1) + "bb": budget 2
        // should keep "a" and the replacement char (2 width), dropping "bb".
        let raw: &[u8] = b"a\xFFbb";
        let cands = [cand(raw, None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 2);
        assert_eq!(plan.rows[0], b"a\xFF"); // original bytes, not U+FFFD bytes
    }

    #[test]
    fn invalid_utf8_multi_byte_incomplete_sequence_is_one_replacement_char() {
        let batches = [batch(b"", b"")];
        // \xF0\x9F\x98 is a truncated 4-byte sequence (3 of 4 bytes) at
        // the end of the buffer: from_utf8_lossy's maximal-subpart rule
        // collapses all 3 trailing bytes into a single U+FFFD, not three
        // separate ones (exercising the multi-byte error path, not just
        // the single stray-byte case above).
        let raw: &[u8] = b"ab\xF0\x9F\x98";
        let cands = [cand(raw, None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 40); // no truncation
        assert_eq!(plan.rows[0], raw); // bytes preserved verbatim, never re-encoded
        // "a", "b", one replacement char for all 3 trailing bytes = 3
        // chars -- not 5 (if each trailing byte were its own U+FFFD).
        assert_eq!(plan.cell_ranges[0], span(0, 3));
    }

    // ---- highlight span clipping ----

    #[test]
    fn match_span_is_clipped_to_truncated_cell() {
        let batches = [batch(b"", b"")];
        let cands = [cand(b"abcdef", None, None, 0)];
        // chars [1,5) = "bcde", reaching past the truncation point
        // (width budget 3).
        let spans = vec![vec![span(1, 5)]];
        let plan = build(&cands, &batches, &spans, 10, 3);
        assert_eq!(plan.rows[0], b"abc");
        let m = plan
            .highlights
            .iter()
            .find(|h| h.role == Role::Match)
            .unwrap();
        // Clipped to the 3 retained chars: [1,3) = "bc".
        assert_eq!(m.span, span(1, 3));
    }

    #[test]
    fn match_span_uses_end_exclusive_semantics_not_start_len() {
        // Regression: layout.rs once misread matching::spans()'s
        // end-exclusive ranges as (start, len), which happened to be
        // indistinguishable whenever start == 0. CharSpan now makes that
        // misreading unspellable, and this pins the arithmetic that
        // survives it. "cargo" matched by "g" (substring, found at char
        // index 3) produces the real span matching.rs::spans() would
        // emit: chars [3,4) = "g" alone, i.e. wire len 1 -- not len 4
        // (mistaken as start=3,len=4) and not len 2 (the bug actually
        // observed: end misread as start+len saturating past the
        // candidate).
        let batches = [batch(b"", b"")];
        let cands = [cand(b"cargo", None, None, 0)];
        let spans = vec![vec![span(3, 4)]];
        let plan = build(&cands, &batches, &spans, 10, 40); // no truncation
        assert_eq!(plan.rows[0], b"cargo");
        let m = plan
            .highlights
            .iter()
            .find(|h| h.role == Role::Match)
            .unwrap();
        assert_eq!(m.span, span(3, 4));
        assert_eq!(m.span.len(), 1); // the wire's `len` field
    }

    #[test]
    fn display_text_cell_never_gets_match_highlight() {
        let batches = [batch(b"", b"")];
        let cands = [cand(b"raw", None, Some(b"shown"), 0)];
        // Non-zero start: a d-tag cell must suppress match decoration
        // regardless of what the (otherwise unused) span would resolve to.
        let spans = vec![vec![span(1, 3)]];
        let plan = build(&cands, &batches, &spans, 10, 40);
        assert_eq!(plan.rows[0], b"shown");
        assert!(plan.highlights.iter().all(|h| h.role != Role::Match));
    }

    #[test]
    fn history_numbers_share_a_minimum_five_column_field_and_shift_matches() {
        let batches = [batch(b"", b"")];
        let cands = [
            history_cand(b"one", b"9"),
            history_cand(b"two", b"123"),
            history_cand(b"three", b"123456"),
        ];
        let spans = vec![Vec::new(), vec![span(1, 3)], Vec::new()];
        let plan = build(&cands, &batches, &spans, 10, 13);
        assert_eq!(
            plan.rows,
            vec![
                b"     9  one  ".to_vec(),
                b"   123  two  ".to_vec(),
                b"123456  three".to_vec(),
            ]
        );
        assert_eq!(
            plan.cell_ranges,
            vec![span(0, 11), span(14, 25), span(28, 41)]
        );
        let numbers: Vec<_> = plan
            .highlights
            .iter()
            .filter(|h| h.role == Role::HistoryNumber)
            .map(|h| (h.pos, h.span))
            .collect();
        assert_eq!(
            numbers,
            vec![(1, span(5, 6)), (2, span(17, 20)), (3, span(28, 34))]
        );
        let m = plan
            .highlights
            .iter()
            .find(|h| h.role == Role::Match)
            .unwrap();
        // Row 2 starts at 14; its command starts after 6 columns + 2 spaces.
        assert_eq!((m.pos, m.span), (2, span(23, 25)));
    }

    #[test]
    fn history_number_prefix_uses_the_existing_right_edge_truncation_rule() {
        let batches = [batch(b"", b"")];
        let cands = [history_cand(b"command", b"9")];
        let plan = build(&cands, &batches, &spans_none(1), 10, 5);
        assert_eq!(plan.rows, vec![b"    9".to_vec()]);
        assert_eq!(plan.cell_ranges, vec![span(0, 5)]);
        assert!(
            plan.highlights
                .iter()
                .any(|h| { (h.role, h.pos, h.span) == (Role::HistoryNumber, 1, span(4, 5)) })
        );
    }

    // ---- navigation ----

    #[test]
    fn single_candidate_nav_is_all_self_or_unselected() {
        let batches = [batch(b"", b"")];
        let cands = [cand(b"only", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 40);
        let n = plan.nav[0];
        assert_eq!(
            n,
            Nav {
                next: Transition::Select(1),
                prev: Transition::Deselect,
                left: Transition::Select(1),
                right: Transition::Select(1)
            }
        );
    }

    #[test]
    fn single_column_group_left_right_clamp_to_group_ends() {
        // width forces cols=1 (gmaxw==width); 3 members -> a 1x3 column.
        let batches = [batch(b"", b"")];
        let cands: Vec<Candidate<'_>> = (0..3)
            .map(|_| cand(&b"xxxxxxxxxxxxxxxxxxxx"[..20], None, None, 0))
            .collect();
        let plan = build(&cands, &batches, &spans_none(3), 10, 20);
        assert_eq!(plan.positions.len(), 3);
        // grows == gcount == 3 here, so left/right land on the group's
        // extremes from any position (per the single formula; boundary
        // positions self-reference).
        assert_eq!(
            plan.nav[0],
            Nav {
                next: Transition::Select(2),
                prev: Transition::Deselect,
                left: Transition::Select(1),
                right: Transition::Select(3)
            }
        );
        assert_eq!(
            plan.nav[1],
            Nav {
                next: Transition::Select(3),
                prev: Transition::Select(1),
                left: Transition::Select(1),
                right: Transition::Select(3)
            }
        );
        assert_eq!(
            plan.nav[2],
            Nav {
                next: Transition::Select(3),
                prev: Transition::Select(2),
                left: Transition::Select(1),
                right: Transition::Select(3)
            }
        );
    }

    #[test]
    fn ragged_last_column_nav_clamps_within_group() {
        // 5 narrow members, width forces cols=3 (gmaxw=1 -> cols=clamp
        // (floor(9/3),1,8)=3), so grows=ceil(5/3)=2, gcount=min(6,5)=5,
        // recompressed cols stays 3. Column-major layout:
        // col1: pos1,pos2 ; col2: pos3,pos4 ; col3: pos5 (ragged, no pos6).
        let batches = [batch(b"", b"")];
        let cands: Vec<Candidate<'_>> = (0..5).map(|_| cand(b"x", None, None, 0)).collect();
        let plan = build(&cands, &batches, &spans_none(5), 10, 7);
        assert_eq!(plan.positions.len(), 5);
        // pos5 is alone in its column (grows=2): left = max(1, 5-2) = 3.
        let n5 = plan.nav[4];
        assert_eq!(n5.left, Transition::Select(3));
        assert_eq!(n5.right, Transition::Select(5)); // min(5, 5+2) clamped to group end
    }

    #[test]
    fn positions_map_back_to_source_candidates() {
        let batches = [batch(b"", b"")];
        let cands = [cand(b"a", None, None, 0), cand(b"b", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(2), 10, 40);
        assert_eq!(plan.positions, vec![0, 1]);
    }

    #[test]
    fn positions_follow_column_major_position_order_not_render_scan_order() {
        // Regression (external audit blocker): `positions` was once
        // pushed in the render loop's (row, col) *scan* order, which
        // only matches position order when grows == 1. 5 single-char
        // candidates a..e at rows=2, width=7 force gmaxw=1, cols=3,
        // grows=2, gcount=5 -- the exact grid the audit's black-box
        // repro used, where the scan order (a,c,e,b,d) diverges from
        // position order (a,b,c,d,e), so confirming a candidate inserted
        // its neighbor's text.
        let batches = [batch(b"", b"")];
        let cands: Vec<Candidate<'_>> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|w| cand(w.as_bytes(), None, None, 0))
            .collect();
        let plan = build(&cands, &batches, &spans_none(5), 2, 7);
        // Column-major placement: col1=[a,b], col2=[c,d], col3=[e] (ragged).
        assert_eq!(plan.rows, vec![b"a  c  e".to_vec(), b"b  d".to_vec()]);
        // positions[pos-1] must be the candidate at position `pos` in
        // rank order (a=0,b=1,c=2,d=3,e=4) -- NOT the render scan order
        // (a,c,e,b,d) the bug produced.
        assert_eq!(plan.positions, vec![0, 1, 2, 3, 4]);
        // Cross-validate every other position-indexed output against the
        // same grid by hand, per the audit's request to check them together.
        // char offsets: row0 "a  c  e" is 7 chars + \n -> row1 starts at 8.
        assert_eq!(
            plan.cell_ranges,
            vec![
                span(0, 1),   // a: row0, col1
                span(8, 9),   // b: row1, col1
                span(3, 4),   // c: row0, col2 (after "a  ")
                span(11, 12), // d: row1, col2 (after "b  ")
                span(6, 7),   // e: row0, col3 (after "a  c  ")
            ]
        );
        // nav: next/prev walk positions 1..=5 sequentially; left/right
        // jump by grows=2 within the single group [1,5].
        assert_eq!(
            plan.nav[0],
            Nav {
                next: Transition::Select(2),
                prev: Transition::Deselect,
                left: Transition::Select(1),
                right: Transition::Select(3)
            }
        ); // a
        assert_eq!(
            plan.nav[1],
            Nav {
                next: Transition::Select(3),
                prev: Transition::Select(1),
                left: Transition::Select(1),
                right: Transition::Select(4)
            }
        ); // b
        assert_eq!(
            plan.nav[2],
            Nav {
                next: Transition::Select(4),
                prev: Transition::Select(2),
                left: Transition::Select(1),
                right: Transition::Select(5)
            }
        ); // c
        assert_eq!(
            plan.nav[3],
            Nav {
                next: Transition::Select(5),
                prev: Transition::Select(3),
                left: Transition::Select(2),
                right: Transition::Select(5)
            }
        ); // d
        assert_eq!(
            plan.nav[4],
            Nav {
                next: Transition::Select(5),
                prev: Transition::Select(4),
                left: Transition::Select(3),
                right: Transition::Select(5)
            }
        ); // e
    }

    #[test]
    fn history_is_single_column_with_position_one_at_the_bottom() {
        let batches = [batch(b"", b"")];
        let cands: Vec<Candidate<'_>> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|w| cand(w.as_bytes(), None, None, 0))
            .collect();
        let plan = super::build(
            &cands,
            &batches,
            Options {
                row_budget: 5,
                width: 40,
                style: Style::History,
                offset: 0,
                selected: 1,
            },
            |_| Vec::new(),
        );

        // Logical positions and insertion lookup stay newest-first even
        // though their visual rows run oldest-to-newest from top to bottom.
        assert_eq!(plan.rows, vec![b"e", b"d", b"c", b"b", b"a"]);
        assert_eq!(plan.positions, vec![0, 1, 2, 3, 4]);
        assert_eq!(
            plan.cell_ranges,
            vec![span(8, 9), span(6, 7), span(4, 5), span(2, 3), span(0, 1)]
        );
        assert_eq!(
            plan.nav,
            vec![
                Nav {
                    next: Transition::Select(2),
                    prev: Transition::Close,
                    left: Transition::Select(1),
                    right: Transition::Select(5),
                },
                Nav {
                    next: Transition::Select(3),
                    prev: Transition::Select(1),
                    left: Transition::Select(1),
                    right: Transition::Select(5),
                },
                Nav {
                    next: Transition::Select(4),
                    prev: Transition::Select(2),
                    left: Transition::Select(1),
                    right: Transition::Select(5),
                },
                Nav {
                    next: Transition::Select(5),
                    prev: Transition::Select(3),
                    left: Transition::Select(1),
                    right: Transition::Select(5),
                },
                Nav {
                    next: Transition::Select(5),
                    prev: Transition::Select(4),
                    left: Transition::Select(1),
                    right: Transition::Select(5),
                },
            ]
        );
    }

    #[test]
    fn history_nav_marks_window_edges() {
        let cands: Vec<_> = ["a", "b", "c", "d", "e"]
            .iter()
            .map(|w| cand(w.as_bytes(), None, None, 0))
            .collect();
        let plan = super::build(
            &cands,
            &[],
            Options {
                row_budget: 3,
                width: 40,
                style: Style::History,
                offset: 1,
                selected: 2,
            },
            |_| Vec::new(),
        );
        assert_eq!(plan.nav[0].prev, Transition::Replan(1));
        assert_eq!(plan.nav[0].left, Transition::Replan(1));
        assert_eq!(plan.nav[0].next, Transition::Select(2));
        assert_eq!(plan.nav[2].next, Transition::Replan(5));
        assert_eq!(plan.nav[2].left, Transition::Replan(1));
        assert_eq!(plan.nav[2].right, Transition::Select(3));
    }

    #[test]
    fn empty_candidates_yield_empty_plan() {
        let plan = build(&[], &[], &[], 10, 40);
        assert_eq!(plan, Plan::default());
    }

    // ---- external audit: contract boundary cases ----

    #[test]
    fn non_fitting_headed_group_stops_layout_even_if_a_later_group_would_fit() {
        // g1 (1 member) fits fully with its heading; g2 (1 member,
        // headed) then can't fit (budget left is 1, needs 2) and is a
        // *non-first* group, so the whole layout stops there -- even
        // though the headingless "" bucket that comes third (by
        // first-occurrence) would trivially fit in the 1 row left over.
        let batches = [batch(b"g1", b""), batch(b"g2", b""), batch(b"", b"")];
        let cands = [
            cand(b"a", None, None, 0), // group "g1": fits (heading + 1 row = 2)
            cand(b"b", None, None, 1), // group "g2": needs 2, only 1 left -> drop + stop
            cand(b"c", None, None, 2), // headingless bucket: would fit alone, never reached
        ];
        let sources = compose_cell_sources(&cands);
        let groups = group_candidates(&cands, &batches, &sources);
        let placed = window_geometry(&groups, 3, 40, Style::Grid, 0);
        let grid = render_grid(&groups, placed, |idx| &sources[idx], 40, Style::Grid);
        assert_eq!(grid.rows, vec![b"g1".to_vec(), b"a".to_vec()]);
        assert_eq!(grid.positions, vec![0]); // only "a"; "b" and "c" both absent
    }

    #[test]
    fn heading_text_is_fixed_by_the_groups_first_occurring_batch() {
        // Two batches share the group key "grp" but carry different `X`.
        // The heading must come from whichever batch's candidate
        // *first* established the group, not from a later member that
        // happens to join the same key with a different heading text.
        let batches = [
            batch(b"grp", b"First Heading"),
            batch(b"grp", b"Second Heading"),
        ];
        let cands = [cand(b"a", None, None, 0), cand(b"b", None, None, 1)];
        let plan = build(&cands, &batches, &spans_none(2), 10, 40);
        let headings: Vec<_> = plan
            .highlights
            .iter()
            .filter(|h| h.role == Role::Heading)
            .collect();
        assert_eq!(
            headings.len(),
            1,
            "both members share one group -> one heading"
        );
        assert_eq!(plan.rows[0], b"First Heading");
        assert!(plan.rows.iter().all(|r| r != b"Second Heading"));
    }

    #[test]
    fn default_group_name_has_no_group_even_with_a_non_empty_heading() {
        // J == "-default-" reads as no key regardless of X (X is not a
        // fallback here -- the -default- override short-circuits before
        // X is ever consulted). Contrast with `heading_prefers_x_falls_
        // back_to_j`, where an *empty* J does fall back to X.
        let batches = [batch(b"-default-", b"Some Heading")];
        let cands = [cand(b"a", None, None, 0)];
        let plan = build(&cands, &batches, &spans_none(1), 10, 40);
        assert_eq!(plan.rows, vec![b"a".to_vec()]); // no heading row
        assert!(plan.highlights.iter().all(|h| h.role != Role::Heading));
    }

    proptest::proptest! {
        #[test]
        fn window_end_is_monotonic_across_group_boundaries(
            specs in proptest::collection::vec((1usize..15, 1usize..30, proptest::bool::ANY), 1..8),
            rows in 1usize..10,
            width in 1usize..90,
        ) {
            let groups: Vec<_> = specs.iter().map(|&(count, max_width, heading)| Group {
                key: if heading { b"g" } else { b"" }, heading: b"heading",
                members: (0..count).collect(), max_width,
            }).collect();
            let total: usize = specs.iter().map(|s| s.0).sum();
            let mut previous = 0;
            for start in 0..total {
                let end = start + window_geometry(&groups, rows, width, Style::Grid, start)
                    .iter().map(|g| g.count).sum::<usize>();
                proptest::prop_assert!(end >= previous, "start={start}, end={end}, previous={previous}");
                previous = end;
            }
        }
    }
}
