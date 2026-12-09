import { describe, expect, it } from "vitest";
import { viewsFor } from "./roles";

describe("役割ごとのメニュー", () => {
  it.each([
    [["doctor"], ["patients", "break_glass"]],
    [["nurse"], ["patients", "break_glass"]],
    [["clerk"], ["patients"]],
    [["admin"], ["access"]],
    [["auditor"], ["audit", "access"]],
    [[], []],
  ] as const)("%j → %j", (roles, views) => {
    expect(viewsFor([...roles])).toEqual(views);
  });
  it("管理者には患者・監査のメニューを出さない（職務分掌）", () => {
    expect(viewsFor(["admin"])).not.toContain("patients");
    expect(viewsFor(["admin"])).not.toContain("audit");
  });
});
