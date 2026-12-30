import { expect, test } from "@playwright/test";

const encode = (walk: unknown) =>
  "/walk.html#" + Buffer.from(JSON.stringify(walk)).toString("base64url");
const shared = { v: 1, stops: ["汀岸咖啡", "河边石桥"], note: "坐窗边，出来沿河走到桥上看落日。" };

for (const width of [320, 390, 1280]) {
  test(
    "save, adapt and pass on only the reviewed walk at " + width,
    async ({ browser, baseURL }, testInfo) => {
      if (!baseURL) throw new Error("Missing test origin");
      const context = await browser.newContext({
        baseURL,
        locale: "zh-CN",
        viewport: { width, height: 844 },
      });
      await context.grantPermissions(["clipboard-read", "clipboard-write"], { origin: baseURL });
      const page = await context.newPage();
      const errors: string[] = [];
      page.on("pageerror", (error) => errors.push(error.message));
      page.on("console", (msg) => {
        if (msg.type() === "error") errors.push(msg.text());
      });
      page.on("request", (request) => {
        if (!request.url().startsWith(baseURL + "/")) errors.push("external request");
      });
      const fragment = process.env.ROAMORROW_TEST_WALK_FRAGMENT;
      await page.goto(fragment ? "/walk.html#" + fragment : encode(shared));
      await expect(page.getByRole("heading", { name: "送你一段散步" })).toBeVisible();
      await expect(page.locator("li")).toHaveCount(2);
      await expect(page.locator("li a").first()).toHaveAttribute(
        "href",
        "https://maps.apple.com/?q=" + encodeURIComponent(shared.stops[0]!),
      );
      await page.screenshot({ path: testInfo.outputPath("received.png"), fullPage: true });
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
      expect(
        await page.locator("#day").evaluate((field) => field.clientWidth),
      ).toBeGreaterThanOrEqual(126);
      await page.getByText("保存计划").click();
      await page.reload();
      await page.getByText("我的散步", { exact: true }).click();
      await page.getByText("查看", { exact: true }).click();
      await page.getByText("改编这段散步").click();
      await expect(page.locator("#note")).toHaveValue("");
      await page.locator(".edit input").first().fill("铁路车站");
      await page.getByText("＋ 加一站").click();
      await page.locator(".edit input").last().fill("旧书店");
      await page.locator("#note").fill("从车站往河边走。");
      await page.getByText("预览新版本").click();
      await page.getByText("复制分享链接").click();
      await expect(page.getByRole("status")).toHaveText("分享链接已复制。");
      const url = await page.evaluate(() => navigator.clipboard.readText());
      const next = JSON.parse(Buffer.from(new URL(url).hash.slice(1), "base64url").toString());
      expect(next).toEqual({
        v: 1,
        stops: ["铁路车站", "河边石桥", "旧书店"],
        note: "从车站往河边走。",
      });
      const other = await browser.newPage({ locale: "en-US" });
      await other.goto(url);
      await expect(other.locator("li")).toHaveCount(3);
      await other.getByText("Save plan").click();
      await expect(other.getByRole("status")).toContainText("Saved");
      await other.close();
      await page.screenshot({ path: testInfo.outputPath("remix.png"), fullPage: true });
      await page.goto(encode({ ...shared, track: [1, 2] }));
      await expect(page.getByText("无法打开散步")).toBeVisible();
      await page.goto(encode({ ...shared, note: "<b>plain</b>" }));
      await expect(page.locator("blockquote")).toHaveText("<b>plain</b>");
      await expect(page.locator("blockquote b")).toHaveCount(0);
      expect(errors).toEqual([]);
      await context.close();
    },
  );
}

test("keep feedback clear of mobile browser controls and preserve saved editions", async ({
  page,
}) => {
  await page.setViewportSize({ width: 393, height: 740 });
  await page.goto(encode(shared));
  const save = page.getByRole("button", { name: "Save plan" });
  await save.click();
  const feedback = page.getByRole("status");
  await expect(feedback).toContainText("Saved");
  await expect(feedback).toBeInViewport({ ratio: 1 });
  expect(
    await feedback.evaluate((el) => innerHeight - el.getBoundingClientRect().bottom),
  ).toBeGreaterThanOrEqual(86);
  await page.getByText("Adapt this walk").click();
  await page.locator(".edit input").first().fill("Bookshop");
  await page.getByText("Preview copy").click();
  await save.click();
  await save.click();
  await page.reload();
  await page.getByText("My walks", { exact: true }).click();
  await expect(page.locator("article")).toHaveCount(2);
  const open = (name: string) =>
    page.locator("article").filter({ hasText: name }).getByText("Open").click();
  await open("Bookshop");
  await expect(page.getByText("Copy link")).toBeVisible();
  await page.getByText("My walks", { exact: true }).click();
  await open(shared.stops[0]!);
  await expect(page.getByText("Copy link")).toHaveCount(0);
});

test("an unchanged edition never overwrites the received plan", async ({ page }) => {
  await page.goto(encode({ ...shared, note: "" }));
  const save = page.getByRole("button", { name: "Save plan" });
  await save.click();
  await page.getByText("Adapt this walk").click();
  await page.getByText("Preview copy").click();
  await save.click();
  await save.click();
  await page.reload();
  await save.click();
  await page.getByText("My walks", { exact: true }).click();
  await expect(page.locator("article")).toHaveCount(2);
  await expect(page.locator("article").filter({ hasText: "Your edition" })).toHaveCount(1);
  await page.locator("article").filter({ hasText: "Received" }).getByText("Open").click();
  await expect(page.getByText("Copy link")).toHaveCount(0);
});
