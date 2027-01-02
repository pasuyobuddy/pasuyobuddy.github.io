// Mira Wellness email sender (Supabase Edge Function "mb-email")
//
// Called by a Database Webhook every time a row is added to mb_emails (new booking emails).
// It sends every waiting email through Resend (resend.com, free for small numbers).
//
// Secrets it needs (Supabase > Edge Functions > Secrets):
//   RESEND_API_KEY  = the API key from resend.com (Toni types it himself)
//   MB_EMAIL_FROM   = optional, default "Mira Wellness <bookings@mirawellnessph.com>" (the domain must be verified in Resend)
//   MB_EMAIL_SITE_URL = optional, where the email buttons go (default https://mirawellnessph.com/)
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
//
// Safety: the request body is ignored. The function only sends emails that are waiting in the database,
// and claims each one first, so an email is never sent twice.

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SB_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const SITE = (Deno.env.get("MB_EMAIL_SITE_URL") || "https://mirawellnessph.com/").replace(/\/?$/, "/");   // links in the emails
const FROM = Deno.env.get("MB_EMAIL_FROM") || "Mira Wellness <bookings@mirawellnessph.com>";

const sbHeaders = { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, "Content-Type": "application/json" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

type Mail = { subject: string; heading: string; lines: string[]; button: string; link: string; extra?: string; rows?: [string, string][] };

const peso = (v: unknown) => "₱" + Number(v || 0).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export function build(kind: string, d: Record<string, any>): Mail {
  const what = `${d.type || "Massage"}${d.duration ? " " + d.duration + " min" : ""}`;
  const details = [`<b>${esc(what)}</b>`, `${esc(d.when)}${d.area ? " · " + esc(d.area) : ""}`];
  if (kind === "therapist_new" || kind === "spa_new") {
    const spa = kind === "spa_new";
    return {
      subject: spa ? "🔔 New booking request for your spa" : "🔔 You have a new booking request",
      heading: spa ? "New booking request for your spa" : "Someone wants to book you!",
      lines: [esc(d.body), spa ? "Open your spa page and choose a therapist before the time runs out." : "Answer fast in the app, before another therapist takes it."],
      button: spa ? "Open my spa" : "Open Mira Wellness",
      link: new URL(d.link || (spa ? "spa.html#bookings" : "therapist.html#bookings"), SITE).href,
      extra: spa ? "" : `Removed the app? Open the button above on your phone and tap <b>Install</b> or <b>Add to Home screen</b>. You won't miss the next booking.`,
    };
  }
  if (kind === "customer_new") {
    const who = d.spa ? esc(d.spa) : d.therapist ? esc(d.therapist) : "therapists near you";
    return {
      subject: "We got your booking request ✅",
      heading: "Thank you for booking with Mira Wellness!",
      lines: [...details, `We sent your request to <b>${who}</b>. You will get a notice in the app as soon as it is accepted (usually within ${esc(d.minutes || 15)} minutes).`,
        "Please keep your phone on. Pay only in the app."],
      button: "See my booking",
      link: new URL("index.html#bookings", SITE).href,
    };
  }
  if (kind === "customer_receipt") {
    const rows: [string, string][] = [["Professional fee", peso(d.prof)]];
    if (Number(d.transpo) > 0) rows.push(["Transpo fee", peso(d.transpo)]);
    if (Number(d.ondemand) > 0) rows.push(["On demand", peso(d.ondemand)]);
    if (Number(d.rush) > 0) rows.push([`${d.rush_label || "Rush hour"} charge`, peso(d.rush)]);
    rows.push([d.taxed ? "Total (tax included)" : "Total", peso(d.total)]);   // the last row is the total
    return {
      subject: `Your Mira Wellness receipt, booking ${d.ref}`,
      heading: "Thank you! Here is your booking receipt",
      lines: [`Booking ${esc(d.ref)}<br>${esc(d.when)}<br><b>${esc(what)}</b>${d.therapist ? `<br>Therapist: ${esc(d.therapist)}` : ""}`],
      rows,
      button: "Rate your massage",
      link: new URL("index.html#bookings", SITE).href,
      extra: `${d.online ? "Paid online." : "Paid to your therapist (cash or GCash)."} This is a booking summary, not an official BIR receipt or invoice.`,
    };
  }
  if (kind !== "admin_new") throw new Error("unknown email kind: " + kind);
  return {
    subject: `New booking ${d.ref || ""}: ${what}`,
    heading: "New booking",
    lines: [...details, `Customer: ${esc(d.customer)}`, d.spa ? `Spa: ${esc(d.spa)}` : d.therapist ? `Therapist: ${esc(d.therapist)}` : "Sent to nearby therapists",
      d.price ? `Price: ₱${esc(d.price)}` : ""].filter(Boolean),
    button: "Open Admin",
    link: new URL("admin.html#bookings", SITE).href,
  };
}

export function html(m: Mail): string {
  return `<!doctype html><html><body style="margin:0;background:#f1f6f2;font-family:Arial,Helvetica,sans-serif;color:#1d2b22">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:20px 10px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;background:#ffffff;border-radius:14px;overflow:hidden">
<tr><td style="background:#0a4a2a;color:#ffffff;padding:16px 20px;font-size:20px;font-weight:bold">Mira Wellness</td></tr>
<tr><td style="padding:20px"><h2 style="margin:0 0 12px;font-size:19px;color:#0a4a2a">${esc(m.heading)}</h2>
${m.lines.map((l) => `<p style="margin:0 0 10px;font-size:15px;line-height:1.45">${l}</p>`).join("")}${m.rows ? `
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:14px 0;font-size:15px">${m.rows.map(([a, b], i) => {
    const last = i === m.rows!.length - 1, st = last ? "padding:12px 10px;background:#e6f3ea;color:#0a4a2a;font-weight:bold;font-size:17px" : "padding:10px;border-bottom:1px solid #e3ece6";
    return `<tr><td style="${st}">${esc(a)}</td><td align="right" style="${st};white-space:nowrap">${esc(b)}</td></tr>`; }).join("")}</table>` : ""}
<p style="margin:18px 0"><a href="${esc(m.link)}" style="background:#1f8a4c;color:#ffffff;text-decoration:none;padding:12px 22px;border-radius:24px;font-weight:bold;display:inline-block">${esc(m.button)}</a></p>
${m.extra ? `<p style="margin:0;font-size:13px;color:#5b6b61;line-height:1.4">${m.extra}</p>` : ""}
</td></tr><tr><td style="padding:12px 20px;font-size:12px;color:#7a877f;border-top:1px solid #e3ece6">You get this email because of a booking in Mira Wellness, a home-service massage app in Metro Manila.</td></tr>
</table></td></tr></table></body></html>`;
}

const text = (m: Mail) => [m.heading, "", ...m.lines.map((l) => l.replace(/<br>/g, "\n").replace(/<[^>]+>/g, "").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'")), ...(m.rows || []).map(([a, b]) => `${a}: ${b}`), "", `${m.button}: ${m.link}`, ...(m.rows && m.extra ? ["", m.extra] : [])].join("\n");

const patch = (q: string, body: unknown, ret = false) =>
  fetch(`${SB_URL}/rest/v1/mb_emails?${q}`, { method: "PATCH", headers: { ...sbHeaders, Prefer: ret ? "return=representation" : "return=minimal" }, body: JSON.stringify(body) });

export async function run(): Promise<Record<string, unknown>> {
  const key = Deno.env.get("RESEND_API_KEY");
  if (!key) return { skipped: "RESEND_API_KEY secret not set" };
  // emails waiting more than a day are not worth sending any more
  await patch(`status=eq.queued&created_at=lt.${new Date(Date.now() - 864e5).toISOString()}`, { status: "skipped", error: "too old" });
  const list = await (await fetch(`${SB_URL}/rest/v1/mb_emails?status=eq.queued&select=id&order=id&limit=25`, { headers: sbHeaders })).json();
  let sent = 0, failed = 0;
  for (const { id } of Array.isArray(list) ? list : []) {
    const rows = await (await patch(`id=eq.${id}&status=eq.queued`, { status: "sending" }, true)).json();
    if (!Array.isArray(rows) || !rows.length) continue;   // another run took it
    const e = rows[0];
    let m: Mail;
    try { m = build(e.kind, e.data || {}); } catch (x) { failed++; await patch(`id=eq.${e.id}`, { status: "failed", error: String(x).slice(0, 300) }); continue; }
    const r = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json", "Idempotency-Key": `mb-email-${e.id}` },
      body: JSON.stringify({ from: FROM, to: [e.to_email], subject: m.subject, html: html(m), text: text(m) }),
    });
    if (r.ok) { sent++; await patch(`id=eq.${e.id}`, { status: "sent", sent_at: new Date().toISOString(), tries: e.tries + 1, error: "" }); continue; }
    const err = (await r.text()).slice(0, 300);
    const again = (r.status === 429 || r.status >= 500) && e.tries < 2;   // busy: try again next time
    failed++;
    await patch(`id=eq.${e.id}`, { status: again ? "queued" : "failed", tries: e.tries + 1, error: `${r.status} ${err}` });
    console.error("Resend error", r.status, err);
  }
  return { sent, failed };
}

if (typeof Deno !== "undefined" && (Deno as any).serve) {
  Deno.serve(async () => {
    try { return json(await run()); } catch (e) { console.error(e); return json({ error: String(e) }, 500); }
  });
}
