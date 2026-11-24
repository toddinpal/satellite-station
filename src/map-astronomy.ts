import { Body, EquatorFromVector, GeoVector, RotateVector, Rotation_EQJ_EQD, SiderealTime } from "astronomy-engine";

let cached: { minute: number; sun: number[]; moon: number[] } | undefined;

export function mapAstronomy(timeMs: number) {
  const minute = Math.floor(timeMs / 60_000);
  if (!cached || cached.minute !== minute) {
    const time = new Date(timeMs);
    const rotation = Rotation_EQJ_EQD(time);
    const sidereal = SiderealTime(time);
    function subpoint(body: Body) {
      const equatorial = EquatorFromVector(RotateVector(rotation, GeoVector(body, time, true)));
      const longitude = (15 * (equatorial.ra - sidereal) + 540) % 360 - 180;
      return [equatorial.dec, longitude];
    }
    cached = { minute, sun: subpoint(Body.Sun), moon: subpoint(Body.Moon) };
  }
  return { sun: cached.sun, moon: cached.moon };
}
