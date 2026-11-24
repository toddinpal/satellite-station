export function maidenheadGrid(latitudeDeg: number, longitudeDeg: number): string {
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
  // Work in subsquares and include the upper coordinate bounds in the last cell.
  const longitude = Math.min(4319, Math.floor((longitudeDeg + 180) * 12));
  const latitude = Math.min(4319, Math.floor((latitudeDeg + 90) * 24));
  const field = alphabet[Math.floor(longitude / 240)] + alphabet[Math.floor(latitude / 240)];
  const square = `${Math.floor(longitude / 24) % 10}${Math.floor(latitude / 24) % 10}`;
  const subsquare = alphabet[longitude % 24] + alphabet[latitude % 24];
  return field + square + subsquare;
}

export function maidenheadCenter(value: unknown) {
  const grid = typeof value === "string" ? value.trim().toUpperCase() : "";
  if (!/^[A-R]{2}\d{2}(?:[A-X]{2}(?:\d{2})?)?$/.test(grid)) {
    throw new Error("Enter a valid 4-, 6-, or 8-character Maidenhead locator.");
  }
  const cell = (axis: number) => {
    let degrees = (grid.charCodeAt(axis) - 65) * 10 + Number(grid[axis + 2]);
    let size = 1;
    if (grid.length >= 6) {
      size /= 24;
      degrees += (grid.charCodeAt(axis + 4) - 65) * size;
    }
    if (grid.length === 8) {
      size /= 10;
      degrees += Number(grid[axis + 6]) * size;
    }
    return degrees + size / 2 - 90;
  };
  return { latitudeDeg: cell(1), longitudeDeg: cell(0) * 2 };
}
