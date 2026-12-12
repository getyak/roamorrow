import type { Locale } from "./copy";

/** A map layout illustration, with no invented experience, rating or freshness facts. */
export function DayPageMock({ locale }: { locale: Locale }) {
  const zh = locale === "zh";
  return (
    <div className="flex min-h-[530px] w-[264px] max-w-full flex-col bg-bg-warm text-fg-primary">
      <div className="border-b border-border-default px-5 pb-4 pt-8">
        <p className="font-display text-[18px] font-medium">Roamorrow</p>
        <p className="mt-1 text-[14px] text-fg-muted">
          {zh ? "挑一件想做的事。" : "A few things to do. You choose."}
        </p>
      </div>
      <div className="relative min-h-48 flex-1 overflow-hidden bg-accent-soft">
        <svg
          className="absolute inset-0 h-full w-full text-accent"
          viewBox="0 0 264 250"
          role="img"
          aria-label={
            zh
              ? "地图布局示意，不代表实际位置或路线"
              : "Map layout illustration, not a live map or a route"
          }
        >
          <path
            d="M0 45H264M0 115H264M0 205H264M48 0V250M124 0V250M214 0V250"
            fill="none"
            stroke="currentColor"
            strokeWidth="2"
            opacity="0.15"
          />
          <path
            d="M-10 230Q90 130 145 95T280 20"
            fill="none"
            stroke="currentColor"
            strokeWidth="22"
            opacity="0.1"
          />
          <circle
            cx="124"
            cy="115"
            r="34"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.5"
            opacity="0.5"
          />
          <path d="M124 103V127M112 115H136" stroke="currentColor" strokeWidth="2" />
        </svg>
        <span className="absolute bottom-3 left-4 right-4 text-[14px] text-fg-muted">
          {zh ? "地图示意 · 非实时" : "Map illustration · not live"}
        </span>
      </div>
      <div className="border-t border-border-default bg-bg-warm px-5 py-5">
        <p className="font-display text-[20px] font-medium leading-snug">
          {zh ? "附近有什么好玩的？" : "Things to do here"}
        </p>
        <p className="mt-2 text-[16px] leading-relaxed text-fg-muted">
          {zh
            ? "点开体验，查看地点、来源和步行导航。"
            : "Open an experience for the place, sources and directions."}
        </p>
        <a
          href="/app"
          className="mt-4 flex min-h-[44px] items-center justify-center rounded-full bg-accent-interactive px-3 py-3 text-center text-[16px] font-medium text-on-accent"
        >
          {zh ? "打开网页地图" : "Open the web map"}
        </a>
      </div>
    </div>
  );
}
