import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { IDLE_TIMEOUT_MS, startIdleTimer } from "./idle";

describe("無操作時の自動ログアウト", () => {
  beforeEach(() => { vi.useFakeTimers(); });
  afterEach(() => { vi.useRealTimers(); });

  it("30分操作がなければログアウト処理を1回だけ呼ぶ", () => {
    const target = new EventTarget();
    const onIdle = vi.fn();
    const stop = startIdleTimer(target, onIdle);
    vi.advanceTimersByTime(IDLE_TIMEOUT_MS - 20_000);
    expect(onIdle).not.toHaveBeenCalled();
    vi.advanceTimersByTime(40_000);
    expect(onIdle).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(IDLE_TIMEOUT_MS);
    expect(onIdle).toHaveBeenCalledTimes(1);
    stop();
  });

  it("操作があれば時間の計測をやり直す", () => {
    const target = new EventTarget();
    const onIdle = vi.fn();
    const stop = startIdleTimer(target, onIdle);
    vi.advanceTimersByTime(IDLE_TIMEOUT_MS - 60_000);
    target.dispatchEvent(new Event("keydown"));
    vi.advanceTimersByTime(IDLE_TIMEOUT_MS - 60_000);
    expect(onIdle).not.toHaveBeenCalled();
    stop();
  });
});
