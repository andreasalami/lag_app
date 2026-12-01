import { describe, expect, it } from "vitest";
import { isJsonObject, readJsonBody } from "../../../supabase/functions/_shared/jsonBody";

const post = (body?: string) => new Request("https://example.test", { method: "POST", body });

describe("Edge JSON body parsing", () => {
  it("counts UTF-8 bytes and accepts a body at the byte limit", async () => {
    await expect(readJsonBody(post('"è"'), 4)).resolves.toEqual({ value: "è" });
    await expect(readJsonBody(post('"è"'), 3)).resolves.toEqual({ status: 413 });
  });

  it("returns a bad request for missing or invalid JSON", async () => {
    await expect(readJsonBody(post(), 32)).resolves.toEqual({ status: 400 });
    await expect(readJsonBody(post("{"), 32)).resolves.toEqual({ status: 400 });
  });

  it("only accepts JSON objects when inspecting request fields", () => {
    expect(isJsonObject({})).toBe(true);
    expect(isJsonObject(null)).toBe(false);
    expect(isJsonObject([])).toBe(false);
    expect(isJsonObject("value")).toBe(false);
  });
});
