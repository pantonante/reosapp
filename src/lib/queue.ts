import type { Paper } from './types';
import { today } from './today.svelte';

// Helpers for the reading Queue. Due dates are stored as local calendar days
// (`YYYY-MM-DD`, the value of an <input type="date">), so all comparisons are
// done on local-midnight dates to avoid UTC off-by-one surprises. `now`
// defaults to the reactive `today.now`, so labels computed in a $derived or a
// template update by themselves when the day rolls over.

export type DueState = 'overdue' | 'today' | 'soon' | 'later' | 'none';

function parseDay(day: string): Date | null {
	const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(day);
	if (!m) return null;
	return new Date(Number(m[1]), Number(m[2]) - 1, Number(m[3]));
}

function startOfToday(now = today.now): Date {
	return new Date(now.getFullYear(), now.getMonth(), now.getDate());
}

/** Whole days from today until `day` (negative when overdue); null when unparsable. */
export function daysUntil(day: string | undefined, now = today.now): number | null {
	if (!day) return null;
	const d = parseDay(day);
	if (!d) return null;
	return Math.round((d.getTime() - startOfToday(now).getTime()) / 86_400_000);
}

export function dueState(day: string | undefined, now = today.now): DueState {
	const n = daysUntil(day, now);
	if (n === null) return 'none';
	if (n < 0) return 'overdue';
	if (n === 0) return 'today';
	if (n <= 7) return 'soon';
	return 'later';
}

/** Short human label: "Today", "Tomorrow", "2d overdue", "Fri", "Dec 12". */
export function formatDue(day: string | undefined, now = today.now): string {
	const n = daysUntil(day, now);
	if (n === null) return '';
	if (n === 0) return 'Today';
	if (n === 1) return 'Tomorrow';
	if (n === -1) return 'Yesterday';
	if (n < 0) return `${-n}d overdue`;
	const d = parseDay(day!)!;
	if (n < 7) return d.toLocaleDateString(undefined, { weekday: 'short' });
	const sameYear = d.getFullYear() === now.getFullYear();
	return d.toLocaleDateString(undefined, {
		month: 'short',
		day: 'numeric',
		...(sameYear ? {} : { year: 'numeric' })
	});
}

/** Local `YYYY-MM-DD` for today + `offset` days, for quick-pick buttons. */
export function dayFromToday(offset: number, now = today.now): string {
	const d = startOfToday(now);
	d.setDate(d.getDate() + offset);
	const mm = String(d.getMonth() + 1).padStart(2, '0');
	const dd = String(d.getDate()).padStart(2, '0');
	return `${d.getFullYear()}-${mm}-${dd}`;
}

/** Text classes for a due label, by urgency. */
export function dueTone(state: DueState): string {
	switch (state) {
		case 'overdue':
			return 'text-destructive';
		case 'today':
			return 'text-amber-500';
		case 'soon':
			return 'text-foreground';
		default:
			return 'text-muted-foreground';
	}
}

/** Queue order: dated papers by due date first, then undated by when they were queued. */
export function compareQueue(a: Paper, b: Paper): number {
	if (a.dueDate && b.dueDate && a.dueDate !== b.dueDate) return a.dueDate < b.dueDate ? -1 : 1;
	if (a.dueDate && !b.dueDate) return -1;
	if (!a.dueDate && b.dueDate) return 1;
	return (a.queuedAt ?? '') < (b.queuedAt ?? '') ? -1 : 1;
}
