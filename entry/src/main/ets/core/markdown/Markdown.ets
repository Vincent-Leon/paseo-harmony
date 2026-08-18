/*
 * A small markdown parser for agent output.
 *
 * Agent messages are markdown-dense — headings, fenced code, tables, bold — and
 * showing them raw makes the client unusable for actually reading what an agent
 * did.
 *
 * Two things shape this beyond ordinary markdown:
 *
 * Streaming. Text arrives token by token, so at any moment the tail may hold an
 * unclosed `**` or an unterminated fence. Emphasis is only applied when its
 * closing delimiter has arrived; an unterminated fence stays a code block. Text
 * therefore never flickers between styled and raw as tokens land — it only ever
 * gains styling.
 *
 * Scope. This renders what agents emit, not the CommonMark spec: no nested
 * lists, no reference links, no HTML, no setext headings. Anything unrecognised
 * stays literal text, which is always a safe outcome.
 */

export enum BlockKind {
  Paragraph = 'paragraph',
  Heading = 'heading',
  Code = 'code',
  Bullet = 'bullet',
  Ordered = 'ordered',
  Table = 'table',
  Quote = 'quote',
  Divider = 'divider',
}

export class InlineSpan {
  text: string;
  bold: boolean = false;
  italic: boolean = false;
  code: boolean = false;
  /** Non-empty when the span is a link target. */
  link: string = '';

  constructor(text: string) {
    this.text = text;
  }
}

export class MarkdownBlock {
  kind: BlockKind;
  /** Heading level 1-6. */
  level: number = 0;
  /** Fence info string, e.g. `ts`. */
  language: string = '';
  /** Raw text for code blocks. */
  text: string = '';
  /** Inline runs for paragraph, heading and quote. */
  spans: InlineSpan[] = [];
  /** One span run per list item. */
  items: InlineSpan[][] = [];
  /** Table cells, first row is the header. */
  rows: string[][] = [];

  constructor(kind: BlockKind) {
    this.kind = kind;
  }
}

const HEADING_PATTERN: RegExp = /^(#{1,6})\s+(.*)$/;
const BULLET_PATTERN: RegExp = /^\s*[-*+]\s+(.*)$/;
const ORDERED_PATTERN: RegExp = /^\s*\d+[.)]\s+(.*)$/;
const QUOTE_PATTERN: RegExp = /^>\s?(.*)$/;
const DIVIDER_PATTERN: RegExp = /^\s*([-*_])\s*(\1\s*){2,}$/;
const FENCE_PATTERN: RegExp = /^\s*```(.*)$/;
const TABLE_DIVIDER_PATTERN: RegExp = /^\s*\|?[\s:|-]+\|[\s:|-]*$/;

function isTableRow(line: string): boolean {
  return line.trim().startsWith('|') && line.trim().length > 1;
}

function splitTableRow(line: string): string[] {
  const trimmed: string = line.trim().replace(/^\|/, '').replace(/\|$/, '');
  return trimmed.split('|').map((cell: string) => cell.trim());
}

/**
 * Splits one line into styled runs.
 *
 * Delimiters are only honoured when their closing partner is present, so a
 * half-streamed `**bold` renders as literal text rather than swallowing the rest
 * of the message.
 */
export function parseInline(text: string): InlineSpan[] {
  return parseInlineRange(text, 0, text.length, 0);
}

/** Guards against pathological nesting; emphasis is never legitimately this deep. */
const MAX_INLINE_DEPTH: number = 8;

/**
 * Scans a range in place.
 *
 * Indices rather than substrings: taking `text.slice(index)` on every iteration
 * copies the remainder each time, which is quadratic and turns a 20 KB message
 * into hundreds of millions of character copies — on device that is a frozen UI
 * thread, not a slow render.
 */
function parseInlineRange(text: string, from: number, to: number, depth: number): InlineSpan[] {
  const spans: InlineSpan[] = [];
  let bufferStart: number = from;
  let index: number = from;

  const flush = (end: number): void => {
    if (end > bufferStart) {
      spans.push(new InlineSpan(text.substring(bufferStart, end)));
    }
  };

  while (index < to) {
    // Inline code first: nothing inside it is markup.
    if (text.startsWith('`', index)) {
      const end: number = text.indexOf('`', index + 1);
      if (end > index && end < to) {
        flush(index);
        const span: InlineSpan = new InlineSpan(text.substring(index + 1, end));
        span.code = true;
        spans.push(span);
        index = end + 1;
        bufferStart = index;
        continue;
      }
    }

    if (depth < MAX_INLINE_DEPTH && text.startsWith('**', index)) {
      const end: number = text.indexOf('**', index + 2);
      if (end > index + 2 && end < to) {
        flush(index);
        for (const inner of parseInlineRange(text, index + 2, end, depth + 1)) {
          inner.bold = true;
          spans.push(inner);
        }
        index = end + 2;
        bufferStart = index;
        continue;
      }
    }

    const marker: string = text.charAt(index);
    if (depth < MAX_INLINE_DEPTH && (marker === '*' || marker === '_')) {
      const end: number = text.indexOf(marker, index + 1);
      // A bare `*` between spaces is a literal asterisk, not emphasis.
      if (end > index + 1 && end < to && text.charAt(index + 1) !== ' ') {
        flush(index);
        for (const inner of parseInlineRange(text, index + 1, end, depth + 1)) {
          inner.italic = true;
          spans.push(inner);
        }
        index = end + 1;
        bufferStart = index;
        continue;
      }
    }

    if (text.startsWith('[', index)) {
      const labelEnd: number = text.indexOf(']', index + 1);
      if (labelEnd > index && labelEnd + 1 < to && text.charAt(labelEnd + 1) === '(') {
        const urlEnd: number = text.indexOf(')', labelEnd + 2);
        if (urlEnd > labelEnd && urlEnd < to) {
          flush(index);
          const span: InlineSpan = new InlineSpan(text.substring(index + 1, labelEnd));
          span.link = text.substring(labelEnd + 2, urlEnd);
          spans.push(span);
          index = urlEnd + 1;
          bufferStart = index;
          continue;
        }
      }
    }

    index += 1;
  }

  flush(to);
  return spans;
}

/** Parses a whole message into blocks. Never throws; unknown syntax stays literal. */
export function parseMarkdown(source: string): MarkdownBlock[] {
  const blocks: MarkdownBlock[] = [];
  const lines: string[] = source.split('\n');
  let index: number = 0;

  while (index < lines.length) {
    const line: string = lines[index];

    if (line.trim().length === 0) {
      index += 1;
      continue;
    }

    const fence: RegExpMatchArray | null = line.match(FENCE_PATTERN);
    if (fence !== null) {
      const block: MarkdownBlock = new MarkdownBlock(BlockKind.Code);
      block.language = fence[1].trim();
      const body: string[] = [];
      index += 1;
      // An unterminated fence is still a code block: mid-stream that is exactly
      // what it is, and treating it as prose would restyle it once it closes.
      while (index < lines.length && lines[index].match(FENCE_PATTERN) === null) {
        body.push(lines[index]);
        index += 1;
      }
      if (index < lines.length) {
        index += 1;
      }
      block.text = body.join('\n');
      blocks.push(block);
      continue;
    }

    if (DIVIDER_PATTERN.test(line)) {
      blocks.push(new MarkdownBlock(BlockKind.Divider));
      index += 1;
      continue;
    }

    const heading: RegExpMatchArray | null = line.match(HEADING_PATTERN);
    if (heading !== null) {
      const block: MarkdownBlock = new MarkdownBlock(BlockKind.Heading);
      block.level = heading[1].length;
      block.spans = parseInline(heading[2]);
      blocks.push(block);
      index += 1;
      continue;
    }

    // A table needs its delimiter row; without it the pipes are just text.
    if (isTableRow(line) && index + 1 < lines.length && TABLE_DIVIDER_PATTERN.test(lines[index + 1])) {
      const block: MarkdownBlock = new MarkdownBlock(BlockKind.Table);
      block.rows.push(splitTableRow(line));
      index += 2;
      while (index < lines.length && isTableRow(lines[index])) {
        block.rows.push(splitTableRow(lines[index]));
        index += 1;
      }
      blocks.push(block);
      continue;
    }

    if (QUOTE_PATTERN.test(line)) {
      const block: MarkdownBlock = new MarkdownBlock(BlockKind.Quote);
      const body: string[] = [];
      while (index < lines.length) {
        const quoted: RegExpMatchArray | null = lines[index].match(QUOTE_PATTERN);
        if (quoted === null) {
          break;
        }
        body.push(quoted[1]);
        index += 1;
      }
      block.spans = parseInline(body.join(' '));
      blocks.push(block);
      continue;
    }

    if (BULLET_PATTERN.test(line) || ORDERED_PATTERN.test(line)) {
      const ordered: boolean = ORDERED_PATTERN.test(line);
      const block: MarkdownBlock = new MarkdownBlock(ordered ? BlockKind.Ordered : BlockKind.Bullet);
      while (index < lines.length) {
        const current: string = lines[index];
        const match: RegExpMatchArray | null = ordered
          ? current.match(ORDERED_PATTERN)
          : current.match(BULLET_PATTERN);
        if (match === null) {
          break;
        }
        block.items.push(parseInline(match[1]));
        index += 1;
      }
      blocks.push(block);
      continue;
    }

    // Paragraph: consume until a blank line or the start of another block.
    const paragraph: string[] = [];
    while (index < lines.length) {
      const current: string = lines[index];
      if (
        current.trim().length === 0 ||
        current.match(FENCE_PATTERN) !== null ||
        current.match(HEADING_PATTERN) !== null ||
        DIVIDER_PATTERN.test(current) ||
        QUOTE_PATTERN.test(current) ||
        BULLET_PATTERN.test(current) ||
        ORDERED_PATTERN.test(current) ||
        isTableRow(current)
      ) {
        break;
      }
      paragraph.push(current);
      index += 1;
    }
    if (paragraph.length > 0) {
      const block: MarkdownBlock = new MarkdownBlock(BlockKind.Paragraph);
      block.spans = parseInline(paragraph.join(' '));
      blocks.push(block);
      continue;
    }

    // The line looked like the start of a block but did not form one — a table
    // row whose delimiter has not streamed in yet is the common case. Emit it as
    // text and step past it: without this the loop re-examines the same line
    // forever, which on device is a frozen UI thread rather than a slow render.
    const literal: MarkdownBlock = new MarkdownBlock(BlockKind.Paragraph);
    literal.spans = parseInline(line);
    blocks.push(literal);
    index += 1;
  }

  return blocks;
}
