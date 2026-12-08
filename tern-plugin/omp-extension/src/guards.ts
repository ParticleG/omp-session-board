// The package's one structural guard for JSON-shaped data it reads from files
// and omp entries; fields stay `unknown` and are checked where they are read.
export function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}
