// A reactive "current day" for date labels (Queue due dates). It only changes
// when the local calendar day rolls over, so anything reading `today.now`
// inside a $derived or template re-renders at midnight and nowhere else.

let now = $state(new Date());
let timer: ReturnType<typeof setTimeout> | undefined;

function sameDay(a: Date, b: Date): boolean {
	return (
		a.getFullYear() === b.getFullYear() &&
		a.getMonth() === b.getMonth() &&
		a.getDate() === b.getDate()
	);
}

function tick() {
	const d = new Date();
	if (!sameDay(d, now)) now = d;
	schedule();
}

function schedule() {
	clearTimeout(timer);
	const n = new Date();
	// One second past the next local midnight.
	const next = new Date(n.getFullYear(), n.getMonth(), n.getDate() + 1, 0, 0, 1);
	timer = setTimeout(tick, next.getTime() - n.getTime());
}

if (typeof window !== 'undefined') {
	schedule();
	// Timers can be paused or late across sleep, so also re-check whenever the
	// window comes back to the foreground.
	window.addEventListener('focus', tick);
	document.addEventListener('visibilitychange', () => {
		if (document.visibilityState === 'visible') tick();
	});
}

export const today = {
	/** The current moment, refreshed only when the calendar day changes. */
	get now() {
		return now;
	}
};
