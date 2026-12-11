type Side = "desktop" | "phone";
type Activity = { id: number; command: string; name?: string; endsAt?: string };

export class StationHandoff {
  private nextId = 0;
  private activities = new Map<number, Activity>();
  private phoneOwnsStation = false;
  private waiting = false;
  private releasing = false;

  fault?: string;

  get owner(): Side | undefined {
    return this.releasing ? undefined : this.phoneOwnsStation ? "phone" : "desktop";
  }

  get activity() {
    return [...this.activities.values()].find(({ command }) => command === "live" || command === "replay");
  }

  status(side: Side, desktopConnected: boolean) {
    const pass = this.activity;
    return { type: "stationControl", owner: this.owner === "desktop" && !desktopConnected && !pass
      ? undefined : this.owner, allowed: this.owner === side,
      waiting: this.waiting, pass, busy: this.activities.size > 0 || this.releasing,
      message: this.fault };
  }

  begin(command: string, name?: string) {
    const id = ++this.nextId;
    this.activities.set(id, { id, command, name });
    return id;
  }

  updatePass(name: unknown, endsAt: unknown) {
    const pass = this.activity;
    if (!pass) return;
    if (typeof name === "string") pass.name = name;
    if (typeof endsAt === "string") pass.endsAt = endsAt;
  }

  finish(id: number) {
    if (!this.activities.delete(id)) return;
    if (this.activities.size) return;
    if (!this.fault) this.releasing = false;
    if (this.waiting && !this.fault) this.phoneOwnsStation = true;
    this.waiting = false;
  }

  cleanupFailed(message: string) {
    this.fault = message;
    this.waiting = false;
  }

  take(action: unknown, passId: unknown) {
    if (action === "cancel") {
      this.waiting = false;
      return false;
    }
    if (action !== "take" && action !== "wait" && action !== "stop") {
      throw new Error("Choose how to take station control.");
    }
    if (this.phoneOwnsStation && !this.releasing) return false;
    if (this.fault) throw new Error(this.fault);
    if (this.releasing) throw new Error("The previous session is still releasing the station.");
    if (action === "stop" && (!this.activity || this.activity.id !== passId)) {
      throw new Error("The desktop pass changed. Review the current station status.");
    }
    if (!this.activities.size) {
      this.phoneOwnsStation = true;
      this.waiting = false;
      return false;
    }
    if (!this.activity) throw new Error("The desktop is finishing a station operation. Try again when it is idle.");
    if (action === "take") throw new Error("A desktop pass is active. Choose Wait until LOS or Stop pass and take control.");
    if (this.activity.id !== passId) throw new Error("The desktop pass changed. Review the current station status.");
    this.waiting = true;
    return action === "stop";
  }

  allowsDesktopCommand(command: string) {
    return this.owner === "desktop" && (!this.waiting || command === "stop" || command === "stopRotatorHome");
  }

  disconnect(side: Side) {
    if (side === "phone") this.waiting = false;
    if (this.owner !== side) return false;
    if (side === "phone") this.phoneOwnsStation = false;
    this.releasing = this.activities.size > 0;
    return this.releasing;
  }
}
