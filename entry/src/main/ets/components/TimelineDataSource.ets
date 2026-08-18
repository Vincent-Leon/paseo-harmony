/*
 * LazyForEach data source for the timeline.
 *
 * ForEach builds a component for every row up front. With markdown rows that is
 * seconds of frozen UI on a long session, and it is also why older history could
 * not be loaded — doubling the row count doubled the freeze.
 *
 * LazyForEach builds only what is visible (plus cachedCount), so cost tracks the
 * screen rather than the conversation. The price is that updates must be
 * announced precisely: an appended row is onDataAdd, a mutated row is
 * onDataChange, and only a wholesale replacement is onDataReloaded.
 */

import { TimelineRow } from '../core/model/Timeline';

export class TimelineDataSource implements IDataSource {
  private rows: TimelineRow[] = [];
  private listeners: DataChangeListener[] = [];

  totalCount(): number {
    return this.rows.length;
  }

  getData(index: number): TimelineRow {
    return this.rows[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener) => item !== listener);
  }

  /** Replaces everything. Used on open, on reset, and after prepending history. */
  reload(rows: TimelineRow[]): void {
    this.rows = rows;
    for (const listener of this.listeners) {
      listener.onDataReloaded();
    }
  }

  /** One new row at the end. */
  appended(rows: TimelineRow[], index: number): void {
    this.rows = rows;
    for (const listener of this.listeners) {
      listener.onDataAdd(index);
    }
  }

  /** One existing row changed in place — a streaming delta or a tool status. */
  changed(rows: TimelineRow[], index: number): void {
    this.rows = rows;
    for (const listener of this.listeners) {
      listener.onDataChange(index);
    }
  }
}
