/** The standard methods, in the order the method menu lists them. */
export const methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"];

const colored = new Set(["GET", "POST", "PUT", "PATCH", "DELETE"]);

/** The CSS color of a method's label; other methods (HEAD, custom ones) stay secondary. */
export function methodColor(method: string): string {
  const upper = method.toUpperCase();
  return colored.has(upper) ? `var(--method-${upper.toLowerCase()})` : "var(--text-secondary)";
}
