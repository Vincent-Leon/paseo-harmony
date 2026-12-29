/*
 * The privacy policy, the terms and the licences, plain text in rawfile/legal. The same privacy
 * policy is published at the address given to AppGallery Connect; the review compares the two.
 *
 * A line starting with "# " is the title, "## " a heading, and "! " a paragraph to emphasise,
 * which is how the policy marks sensitive information.
 */

import { common } from '@kit.AbilityKit';
import { decodeText, toArrayBuffer } from './BundleSource';

/** Raise it when the policy or the terms change in a way people have to accept again. */
export const LEGAL_VERSION: number = 1;

export const LEGAL_PAGE: string = 'pages/Legal';

export type LegalDocument = 'privacy' | 'terms' | 'source';

export function isLegalDocument(value: string | undefined): boolean {
  return value === 'privacy' || value === 'terms' || value === 'source';
}

export class LegalPageParams {
  document: LegalDocument;

  constructor(document: LegalDocument) {
    this.document = document;
  }
}

export enum LegalLineKind {
  Title,
  Heading,
  Strong,
  Body
}

export class LegalLine {
  kind: LegalLineKind;
  text: string;

  constructor(kind: LegalLineKind, text: string) {
    this.kind = kind;
    this.text = text;
  }
}

export function parseLegalText(text: string): LegalLine[] {
  const lines: LegalLine[] = [];
  for (const raw of text.split('\n')) {
    const line: string = raw.trim();
    if (line.length === 0) {
      continue;
    }
    if (line.startsWith('## ')) {
      lines.push(new LegalLine(LegalLineKind.Heading, line.substring(3)));
    } else if (line.startsWith('# ')) {
      lines.push(new LegalLine(LegalLineKind.Title, line.substring(2)));
    } else if (line.startsWith('! ')) {
      lines.push(new LegalLine(LegalLineKind.Strong, line.substring(2)));
    } else {
      lines.push(new LegalLine(LegalLineKind.Body, line));
    }
  }
  return lines;
}

export function readLegalDocument(context: common.Context, document: LegalDocument): LegalLine[] {
  const bytes: Uint8Array = context.resourceManager.getRawFileContentSync(`legal/${document}.txt`);
  return parseLegalText(decodeText(toArrayBuffer(bytes)));
}
