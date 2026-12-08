import { Icon, type IconName } from "./Icon";

/** A message above the request with what can be done about it. Tone is never the only cue: icon and text say it. */
export function Banner({ icon, text, tone = "neutral", children }: { icon: IconName; text: string; tone?: "neutral" | "warning" | "danger"; children?: React.ReactNode }) {
  return (
    <div className={`banner ${tone}`} role={tone === "neutral" ? "status" : "alert"}>
      <Icon name={icon} className="banner-icon" />
      <p className="banner-text">{text}</p>
      {children && <div className="banner-actions">{children}</div>}
    </div>
  );
}
