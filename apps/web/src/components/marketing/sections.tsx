/**
 * Marketing sections — Nav / Hero / Problem / Pillars / Trust / Pricing / Footer
 * Doc: WEB_LANDING_DESIGN.md §4
 *
 * All sections take (copy, locale, homePath) as props so they render identically
 * for /en and /zh routes. The page files (app/page.tsx and app/zh/page.tsx) do
 * the composition — sections know nothing about routing.
 */

import Image from "next/image";
import Link from "next/link";
import { Container } from "./Container";
import { ButtonLink, Chip, Eyebrow, IPhoneFrame, Section } from "./primitives";
import { DayPageMock } from "./DayPageMock";
import { MobileNav } from "./MobileNav";
import { CapabilityMock } from "./CapabilityMocks";
import { resolveDistribution, distributionCopy } from "@/lib/distribution";
import type { Copy, Locale } from "./copy";
import { RoamorrowWordmark } from "@/components/brand/RoamorrowMark";

// Distribution is resolved from validated env (W01). With no validated
// public store/TestFlight URL the real action is the web map (`/app`) and
// iOS availability is stated honestly — the placeholder id0000000000 link
// is gone for good.
const dist = resolveDistribution();

interface Props {
  copy: Copy;
  locale: Locale;
  homePath: string; // "/" or "/zh"
  altPath: string; // "/zh" or "/"
}

/* ============================================================
   Nav
   ============================================================ */

export function MarketingNav({ copy, locale, homePath, altPath }: Props) {
  const items = [
    {
      href: `${homePath === "/" ? "" : homePath}/#features`,
      label: copy.nav.features,
      fullPage: false,
    },
    { href: `/lisbon${locale === "zh" ? "?lang=zh" : ""}`, label: copy.nav.cities },
    { href: locale === "zh" ? "/zh/pricing" : "/pricing", label: copy.nav.pricing },
    { href: locale === "zh" ? "/zh/manifesto" : "/manifesto", label: copy.nav.manifesto },
    { href: "/nomads", label: locale === "zh" ? "旅居选城" : "Nomad cities", fullPage: true },
  ];
  const ctaLabel = distributionCopy(dist.primaryKind, locale).action;
  const ctaHref = dist.primaryHref;
  return (
    <nav
      className="sticky top-0 z-40 border-b border-border-subtle backdrop-blur-xl"
      style={{ background: "color-mix(in oklab, var(--bg-warm) 82%, transparent)" }}
    >
      <Container width="wide">
        <div className="flex h-[72px] items-center justify-between gap-6">
          <Link
            href={homePath}
            className="flex min-h-[44px] items-center gap-2 font-display text-[20px] font-medium tracking-tight"
          >
            <RoamorrowWordmark />
          </Link>
          <div className="hidden items-center gap-1 min-[1120px]:flex">
            {items.map((it) => {
              const NavigationLink = it.fullPage ? "a" : Link;
              return (
                <NavigationLink
                  key={it.href}
                  href={it.href}
                  className="group relative inline-flex min-h-[44px] items-center rounded-md px-3 py-2 font-body text-[14px] font-normal text-fg-muted transition-colors duration-fast hover:text-fg-primary"
                >
                  {it.label}
                  <span
                    aria-hidden
                    className="absolute inset-x-3 -bottom-[2px] h-[1.5px] origin-left scale-x-0 bg-accent transition-transform duration-normal ease-decel group-hover:scale-x-100"
                  />
                </NavigationLink>
              );
            })}
          </div>
          <div className="flex items-center gap-3">
            <Link
              href={altPath}
              className="hidden min-h-[44px] min-w-[44px] items-center justify-center font-mono text-[11px] font-medium uppercase tracking-[0.16em] text-fg-muted hover:text-fg-primary min-[1120px]:inline-flex"
            >
              {copy.langSwitch}
            </Link>
            <ButtonLink
              href={ctaHref}
              variant="primary"
              className="hidden min-[1120px]:inline-flex"
            >
              {ctaLabel}
            </ButtonLink>
            <MobileNav
              items={items}
              langLabel={copy.langSwitch}
              langHref={altPath}
              ctaLabel={ctaLabel}
              ctaHref={ctaHref}
              menuLabel={locale === "zh" ? "打开菜单" : "Open menu"}
              closeLabel={locale === "zh" ? "关闭菜单" : "Close menu"}
            />
          </div>
        </div>
      </Container>
    </nav>
  );
}

/* ============================================================
   Hero
   ============================================================ */

export function Hero({ copy, locale }: Props) {
  const zh = locale === "zh";
  return (
    <section className="py-10 md:py-14 lg:py-20">
      <Container width="wide">
        <div className="grid items-center gap-9 md:grid-cols-2 lg:gap-16">
          <div className="min-w-0">
            <Eyebrow dot="sun">{copy.hero.eyebrow}</Eyebrow>
            <h1 className="travel-headline mt-5">
              {copy.hero.h1Lines.map((line) => (
                <span key={line} className="block">
                  {line}
                </span>
              ))}
            </h1>
            <p className="mt-6 max-w-md text-lg leading-relaxed text-fg-muted lg:text-xl">
              {copy.hero.sub}
            </p>
            <div className="mt-8 flex flex-wrap items-center gap-x-6 gap-y-2">
              <ButtonLink href="/app">{copy.hero.ctaPrimaryWeb}</ButtonLink>
              <a
                href="#features"
                className="inline-flex min-h-11 items-center text-base font-medium text-fg-primary underline decoration-border-default underline-offset-4 hover:decoration-accent"
              >
                {copy.hero.ctaSecondary}
              </a>
            </div>
            <p className="ds-body-sm mt-4 max-w-md" data-testid="hero-ios-status">
              {distributionCopy(dist.primaryKind, locale).status}
            </p>
          </div>
          <figure className="min-w-0">
            <div className="relative aspect-[4/3] overflow-hidden rounded-lg md:aspect-[4/5] lg:aspect-square xl:aspect-[6/5]">
              <Image
                src="/brand/kyoto.jpg"
                fill
                sizes="(min-width: 1360px) 608px, (min-width: 768px) 46vw, 92vw"
                className="object-cover"
                alt={zh ? "京都木屋间的石板小巷" : "A stone alley between wooden houses in Kyoto"}
                loading="eager"
                fetchPriority="high"
              />
            </div>
            <figcaption className="mt-3 flex flex-wrap items-baseline justify-between gap-x-4 text-sm text-fg-muted">
              <span className="font-serif italic">{zh ? "京都，日本" : "Kyoto, Japan"}</span>
              <span>{zh ? "沿着石板路，拐进小巷" : "A turn down a quiet lane"}</span>
            </figcaption>
          </figure>
        </div>
      </Container>
    </section>
  );
}

export function Problem({ copy }: Props) {
  return (
    <Section className="border-y border-border-subtle bg-surface-sunken">
      <Container>
        <div className="grid gap-6 md:grid-cols-3">
          <Eyebrow dot="omen" className="self-start">
            {copy.problem.eyebrow}
          </Eyebrow>
          <div className="space-y-5 md:col-span-2">
            <h2 className="font-serif text-3xl leading-snug md:text-4xl">{copy.problem.title}</h2>
            <p className="ds-body-lg">{copy.problem.body}</p>
          </div>
        </div>
      </Container>
    </Section>
  );
}

export function Pillars({ copy }: Props) {
  return (
    <Section id="features" className="scroll-mt-[72px]">
      <Container>
        <div className="max-w-2xl">
          <Eyebrow dot="sun">{copy.pillars.eyebrow}</Eyebrow>
          <h2 className="ds-display-lg mt-5">{copy.pillars.title}</h2>
          <p className="ds-body-lg mt-4">{copy.pillars.sub}</p>
        </div>
        <div className="mt-10 grid gap-8 md:grid-cols-3">
          {copy.pillars.items.map((item, i) => (
            <article key={item.title} className="border-t border-border-default pt-5">
              <span aria-hidden className="font-mono text-sm text-accent">
                {String(i + 1).padStart(2, "0")}
              </span>
              <h3 className="mt-3 font-serif text-2xl font-medium leading-snug">{item.title}</h3>
              <p className="mt-3 leading-relaxed text-fg-muted">{item.body}</p>
            </article>
          ))}
        </div>
      </Container>
    </Section>
  );
}

type CapKind = "askSolo" | "blindbox" | "capsule" | "omen" | "bestNow" | "brag";

const CAPABILITY_ORDER: {
  kind: CapKind;
  bulletsKey: "askSolo" | "blindbox" | "capsule" | "omen" | "bestNow" | "brag";
}[] = [
  { kind: "askSolo", bulletsKey: "askSolo" },
  { kind: "blindbox", bulletsKey: "blindbox" },
  { kind: "capsule", bulletsKey: "capsule" },
  { kind: "omen", bulletsKey: "omen" },
  { kind: "bestNow", bulletsKey: "bestNow" },
  { kind: "brag", bulletsKey: "brag" },
];

export function Capabilities({ copy, locale }: Props) {
  return (
    <Section id="capabilities" className="border-t border-border-subtle">
      <Container>
        <div className="grid items-center gap-10 md:grid-cols-[1fr_auto] lg:gap-20">
          <div className="min-w-0">
            <Eyebrow dot="sun">{copy.capabilities.eyebrow}</Eyebrow>
            <h2 className="ds-display-xl mt-6 font-display">{copy.capabilities.title}</h2>
            <p className="ds-body-lg mt-6 text-fg-muted">{copy.capabilities.sub}</p>
            <ol className="mt-8 list-decimal space-y-4 pl-5 text-body-lg text-fg-primary marker:text-accent">
              <li>
                {locale === "zh"
                  ? "打开地图，查看当前区域的体验。"
                  : "Open the map and browse experiences in the area."}
              </li>
              <li>
                {locale === "zh"
                  ? "点开一张卡，查看地点、建议时段和来源。"
                  : "Open a card for the place, suggested times, and sources."}
              </li>
              <li>
                {locale === "zh"
                  ? "选择步行导航，在 Google 地图中确认出发点。"
                  : "Choose walking directions and confirm your starting point in Google Maps."}
              </li>
            </ol>
            <ButtonLink href="/app" className="mt-8">
              {copy.hero.ctaPrimaryWeb}
            </ButtonLink>
          </div>
          <div className="flex justify-center">
            <IPhoneFrame className="max-w-full">
              <DayPageMock locale={locale} />
            </IPhoneFrame>
          </div>
        </div>
        <details className="ritual-preview mt-12 border-y border-border-default">
          <summary className="min-h-12 cursor-pointer py-5 pr-12 font-serif text-2xl font-medium text-fg-primary">
            {locale === "zh"
              ? "旅行仪式与 iPhone 界面预览"
              : "Travel rituals and iPhone concepts · Preview"}
          </summary>
          <p className="ds-body-md mt-4 max-w-2xl text-fg-muted">
            {copy.capabilities.intro}{" "}
            {locale === "zh"
              ? "部分旅行仪式和归档页面仅供预览或只读，订阅权益以应用内说明为准。"
              : "Some rituals and archives are previews or read-only. Check the app for what your subscription includes."}
          </p>
          <div className="ritual-preview-pages mt-12 space-y-20">
            {CAPABILITY_ORDER.map(({ kind }, i) => {
              const block = copy[kind];
              const flip = i % 2 === 1;
              return (
                <article
                  key={kind}
                  data-capability={kind}
                  className="grid grid-cols-1 items-center gap-12 md:grid-cols-2 md:gap-20"
                >
                  <div className={flip ? "md:order-2" : ""}>
                    <div className="flex justify-center">
                      <IPhoneFrame tilt={i % 3 === 1} className="max-w-[280px]">
                        <CapabilityMock kind={kind} copy={copy} />
                      </IPhoneFrame>
                    </div>
                  </div>
                  <div className={flip ? "md:order-1" : ""}>
                    <Chip
                      tone={
                        kind === "askSolo"
                          ? "accent"
                          : kind === "blindbox"
                            ? "warning"
                            : kind === "capsule"
                              ? "accent"
                              : kind === "omen"
                                ? "sun"
                                : kind === "bestNow"
                                  ? "success"
                                  : "sun"
                      }
                    >
                      {block.eyebrow} · {locale === "zh" ? "预览" : "Preview"}
                    </Chip>
                    <h3 className="ds-display-lg mt-6 font-display">{block.title}</h3>
                    <p className="ds-body-lg mt-6 text-fg-muted">{block.body}</p>
                    <ul className="mt-8 space-y-4">
                      {block.bullets.map((b, bi) => (
                        <li key={bi} className="flex gap-3">
                          <span
                            aria-hidden
                            className="mt-2 h-1.5 w-1.5 shrink-0 rounded-full bg-accent"
                          />
                          <span className="ds-body-md text-fg-primary">{b}</span>
                        </li>
                      ))}
                    </ul>
                  </div>
                </article>
              );
            })}
          </div>
        </details>
      </Container>
    </Section>
  );
}

/* ============================================================
   Trust — three promises
   ============================================================ */

export function Trust({ copy }: Props) {
  return (
    <Section
      className="relative bg-surface-sunken"
      style={{
        // Soft warm-white bleed at both edges — no hard border, no fake "card
        // dropped into the page" look. Trust is a valley of quieter light.
        boxShadow:
          "inset 0 24px 32px -32px rgba(31,26,20,0.05), inset 0 -24px 32px -32px rgba(31,26,20,0.05)",
      }}
    >
      <Container width="narrow">
        <Eyebrow dot="accent">{copy.trust.eyebrow}</Eyebrow>
        <h2 className="ds-display-xl mt-6 font-display">{copy.trust.title}</h2>
        <div className="mt-16 space-y-12 divide-y divide-border-subtle">
          {copy.trust.items.map((item, i) => (
            <div key={i} className={i === 0 ? "" : "pt-12"}>
              <h3 className="font-display text-[26px] font-medium leading-tight text-fg-primary">
                {item.heading}
              </h3>
              <p className="ds-body-lg mt-4 text-fg-muted">{item.body}</p>
            </div>
          ))}
        </div>
      </Container>
    </Section>
  );
}

/* ============================================================
   Pricing — two-card comparison
   ============================================================ */

export function Pricing({ copy, locale, standalone = false }: Props & { standalone?: boolean }) {
  const Title = standalone ? "h1" : "h2";
  const PlanTitle = standalone ? "h2" : "h3";
  // With no validated store link the plan CTAs honestly route to the
  // availability page, and Free routes to the real web map — never back to
  // the pricing page itself (W01).
  const planHref = dist.iosAvailable ? dist.primaryHref : "/download";
  const planCta = dist.iosAvailable
    ? distributionCopy(dist.primaryKind, locale).action
    : locale === "zh"
      ? "查看 iOS 可用性"
      : "Check iOS availability";
  return (
    <Section id="pricing" className="border-t border-border-subtle">
      <Container>
        <div className="mx-auto max-w-2xl text-center">
          <Eyebrow dot="accent" className="justify-center">
            {copy.pricing.eyebrow}
          </Eyebrow>
          <Title className="ds-display-lg mt-6 font-display">{copy.pricing.title}</Title>
          <p className="ds-body-xl mt-6 text-fg-muted">{copy.pricing.sub}</p>
        </div>

        <div className="mx-auto mt-16 grid max-w-4xl grid-cols-1 gap-6 md:grid-cols-2">
          {/* Monthly */}
          <article className="flex flex-col rounded-xl border border-border-default bg-surface-white p-6 lg:p-10">
            <div className="flex items-baseline justify-between">
              <PlanTitle className="font-display text-[22px] font-medium">
                {copy.pricing.monthly.name}
              </PlanTitle>
            </div>
            <div className="mt-6 flex flex-wrap items-baseline gap-2">
              <span className="font-display text-[26px] font-medium">
                {copy.pricing.monthly.price}
              </span>
              <span className="ds-body-sm">{copy.pricing.monthly.pricePer}</span>
            </div>
            <p className="ds-body-md mt-4 text-fg-muted">{copy.pricing.monthly.tagline}</p>
            <ul className="mt-8 space-y-3">
              {copy.pricing.monthly.features.map((f, i) => (
                <li
                  key={i}
                  className="flex items-start gap-3 font-body text-[15px] text-fg-primary"
                >
                  <CheckGlyph />
                  <span>{f}</span>
                </li>
              ))}
            </ul>
            <div className="mt-auto pt-10">
              <ButtonLink href={planHref} variant="secondary" className="w-full">
                {planCta}
              </ButtonLink>
            </div>
          </article>

          {/* Yearly */}
          <article className="relative flex flex-col rounded-xl border border-accent-border bg-accent-soft p-6 lg:p-10">
            <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
              <PlanTitle className="font-display text-[22px] font-medium">
                {copy.pricing.yearly.name}
              </PlanTitle>
              <Chip tone="accent">{copy.pricing.yearly.badge}</Chip>
            </div>
            <div className="mt-6 flex flex-wrap items-baseline gap-2">
              <span className="font-display text-[26px] font-medium">
                {copy.pricing.yearly.price}
              </span>
              <span className="ds-body-sm">{copy.pricing.yearly.pricePer}</span>
            </div>
            <p className="ds-body-md mt-4 text-fg-muted">{copy.pricing.yearly.tagline}</p>
            <ul className="mt-8 space-y-3">
              {copy.pricing.yearly.features.map((f, i) => (
                <li
                  key={i}
                  className="flex items-start gap-3 font-body text-[15px] text-fg-primary"
                >
                  <CheckGlyph filled />
                  <span>{f}</span>
                </li>
              ))}
            </ul>
            <div className="mt-auto pt-10">
              <ButtonLink href={planHref} variant="primary" className="w-full">
                {planCta}
              </ButtonLink>
            </div>
          </article>
        </div>

        <p className="mx-auto mt-8 max-w-2xl text-center font-body text-[13px] text-fg-muted">
          {copy.pricing.priceNote}
        </p>

        <div className="mt-6 text-center">
          <ButtonLink href="/app" variant="ghost">
            {copy.pricing.free}
          </ButtonLink>
        </div>
      </Container>
    </Section>
  );
}

function CheckGlyph({ filled }: { filled?: boolean }) {
  return (
    <span
      aria-hidden
      className={`mt-[3px] flex h-4 w-4 shrink-0 items-center justify-center rounded-full ${
        filled ? "bg-accent text-bg-warm" : "border border-border-default text-fg-primary"
      }`}
    >
      <svg width="9" height="9" viewBox="0 0 9 9" fill="none">
        <path
          d="M1.5 4.5 L3.5 6.5 L7.5 2.5"
          stroke="currentColor"
          strokeWidth="1.6"
          strokeLinecap="round"
          strokeLinejoin="round"
        />
      </svg>
    </span>
  );
}

/* ============================================================
   Footer
   ============================================================ */

export function Footer({ copy }: Props) {
  return (
    <footer className="border-t border-border-subtle bg-surface-sunken pt-24 pb-16">
      <Container>
        <p className="ds-body-lg max-w-2xl text-fg-primary">{copy.footer.tagline}</p>
        <div className="mt-16 grid grid-cols-2 gap-8 md:grid-cols-4">
          <div className="col-span-2 md:col-span-1">
            <div className="flex min-h-[44px] items-center gap-2 font-display text-[18px] font-medium">
              <RoamorrowWordmark />
            </div>
          </div>
          {copy.footer.columns.map((col) => (
            <div key={col.heading}>
              <h4 className="font-mono text-[11px] font-medium uppercase tracking-[0.16em] text-fg-muted">
                {col.heading}
              </h4>
              <ul className="mt-4 space-y-3">
                {col.links.map((l) => (
                  <li key={l.href}>
                    <Link
                      href={l.href}
                      className="inline-flex min-h-[44px] items-center font-body text-[15px] text-fg-muted hover:text-fg-primary"
                    >
                      {l.label}
                    </Link>
                  </li>
                ))}
              </ul>
            </div>
          ))}
        </div>
        <div className="mt-16 border-t border-border-subtle pt-8 font-body text-[13px] text-fg-muted">
          {copy.footer.bottom}
        </div>
      </Container>
    </footer>
  );
}
