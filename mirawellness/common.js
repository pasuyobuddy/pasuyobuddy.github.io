// Mira Wellness shared code (customer, therapist and admin apps)
(function () {
  "use strict";
  const C = self.MB_CONFIG || {};
  const MB = (window.MB = {});
  MB.version = C.appVersion || "2.42";
  MB.configured = !!(C.supabaseUrl && !/YOUR-PROJECT/.test(C.supabaseUrl) && C.supabaseAnonKey && !/YOUR-ANON/.test(C.supabaseAnonKey));
  MB.sb = MB.configured ? window.supabase.createClient(C.supabaseUrl, C.supabaseAnonKey, {
    auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }
  }) : null;

  MB.AREAS = ["Caloocan", "Las Piñas", "Makati", "Malabon", "Mandaluyong", "Manila", "Marikina", "Muntinlupa", "Navotas",
    "Parañaque", "Pasay", "Pasig", "Pateros", "Quezon City", "San Juan", "Taguig", "Valenzuela"];
  // cities come from the database (Admin > Settings > Countries & cities); the list above is only the fallback
  MB.COUNTRIES = [{ code: "PH", name: "Philippines", flag: "🇵🇭" }];
  MB.CITY_COUNTRY = {}; MB.CITY_REGION = {};
  MB.setCities = (d) => {
    if (!d || !Array.isArray(d.cities) || !d.cities.length) return;
    MB.COUNTRIES = d.countries && d.countries.length ? d.countries : MB.COUNTRIES;
    MB.AREAS = d.cities.map((c) => c.name);
    MB.CITY_COUNTRY = Object.fromEntries(d.cities.map((c) => [c.name, c.country]));
    MB.CITY_REGION = Object.fromEntries(d.cities.map((c) => [c.name, c.region || ""]));
    try { localStorage.setItem("mb_cities", JSON.stringify(d)); } catch (e) {}
  };
  try { MB.setCities(JSON.parse(localStorage.getItem("mb_cities") || "null")); } catch (e) {}
  MB.loadCities = () => MB.rpc("mb_cities_list", {}, { quiet: true }).then(MB.setCities).catch(() => {});
  // groups in display order: [{country, region, label, cities:[...]}]
  MB.cityGroups = () => {
    const out = [], idx = {}, many = MB.COUNTRIES.length > 1;
    MB.AREAS.forEach((a) => {
      const co = MB.CITY_COUNTRY[a] || "PH", rg = MB.CITY_REGION[a] || "", k = co + "|" + rg;
      if (!(k in idx)) { const c = MB.COUNTRIES.find((x) => x.code === co) || { code: co, name: co, flag: "" };
        idx[k] = out.length; out.push({ country: co, region: rg, label: (many ? (c.flag || c.name) + " " : "") + (rg || c.name), cities: [] }); }
      out[idx[k]].cities.push(a);
    });
    return out;
  };
  // <option>s for a city <select>; grouped by country/region when there is more than one group; keeps a hidden/old selected city
  MB.cityOptions = (sel, ph) => {
    const opt = (a) => `<option ${sel === a ? "selected" : ""}>${MB.esc(a)}</option>`;
    let h = `<option value="">${MB.esc(ph || "Choose city")}</option>`;
    if (sel && !MB.AREAS.includes(sel)) h += opt(sel);
    const g = MB.cityGroups();
    if (g.length > 1) h += g.map((x) => `<optgroup label="${MB.esc(x.label)}">${x.cities.map(opt).join("")}</optgroup>`).join("");
    else h += MB.AREAS.map(opt).join("");
    return h;
  };
  // ---------- Pick a place on a map (no GPS or location permission needed) ----------
  MB.CITY_XY = { caloocan: [14.65, 120.983], laspinas: [14.45, 120.983], makati: [14.5547, 121.0244], malabon: [14.6625, 120.957], mandaluyong: [14.5794, 121.0359], manila: [14.5995, 120.9842], marikina: [14.6507, 121.1029],
    muntinlupa: [14.4081, 121.0415], navotas: [14.6667, 120.9417], paranaque: [14.4793, 121.0198], pasay: [14.5378, 121.0014], pasig: [14.5764, 121.0851], pateros: [14.5446, 121.0685], quezoncity: [14.676, 121.0437], sanjuan: [14.6019, 121.0355], taguig: [14.5176, 121.0509], valenzuela: [14.7011, 120.983] };
  MB.cityCenter = (name) => MB.CITY_XY[String(name || "").toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^a-z]/g, "")] || [14.5995, 120.9842];
  // nearest known city to a pin (within 9 km), or "" when none is close
  MB.nearestCity = (lat, lng) => {
    const rad = (x) => x * Math.PI / 180; let best = "", bd = 9;
    (MB.AREAS || []).forEach((a) => { const k = String(a).toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^a-z]/g, ""), c = MB.CITY_XY[k]; if (!c) return;
      const dl = rad(c[0] - lat), dg = rad(c[1] - lng), h = Math.sin(dl / 2) ** 2 + Math.cos(rad(lat)) * Math.cos(rad(c[0])) * Math.sin(dg / 2) ** 2, d = 12742 * Math.asin(Math.sqrt(h));
      if (d < bd) { bd = d; best = a; } });
    return best;
  };
  MB.loadLeaflet = () => new Promise((ok, no) => {
    if (window.L) return ok();
    let n = 2; const one = () => { if (--n === 0) ok(); };
    const l = document.createElement("link"); l.rel = "stylesheet"; l.href = "https://cdnjs.cloudflare.com/ajax/libs/leaflet/1.9.4/leaflet.min.css"; l.onload = one; l.onerror = one; document.head.appendChild(l);
    const sc = document.createElement("script"); sc.src = "https://cdnjs.cloudflare.com/ajax/libs/leaflet/1.9.4/leaflet.min.js"; sc.onload = one; sc.onerror = () => no(new Error("map")); document.head.appendChild(sc);
  });
  // opts: { title, hint, saveText, lat, lng, city, address (set it, even "", to also ask for the address), addressHint,
  //         check(lat,lng) -> {text, bad}, onNear(lat,lng), onSave(lat, lng, address) }. The pin stays in the middle; the person moves the map under it.
  MB.pickMap = async (o) => {
    const ov = document.createElement("div"); ov.className = "pk-ov";
    const askAddr = typeof o.address === "string";
    ov.innerHTML = `<div class="pk-head"><b>${MB.esc(o.title || "Pick a place")}</b><button type="button" class="pk-x" aria-label="Close">✕</button></div>
      <div class="pk-hint">${MB.esc(o.hint || "Zoom in and move the map so the pin is on the exact place.")}</div>
      <form class="pk-search" autocomplete="off"><input type="search" id="pk-q" placeholder="Search your street, barangay or place" enterkeyhint="search"><button type="submit" class="btn sm" id="pk-go">Search</button></form>
      <div class="pk-res hide" id="pk-res"></div>
      <div class="pk-map"><div class="pk-load">Loading the map…</div><div class="pk-pin" aria-hidden="true">📍</div><button type="button" class="pk-me" id="pk-me">📍 My location</button></div>
      <div class="pk-msg hide" id="pk-msg" role="status"></div>
      <div class="pk-foot">${askAddr ? `<label for="pk-addr" class="small" style="margin:0 0 4px;display:block"><b>Your address</b> <span class="muted">(house/unit no., street, barangay, landmark)</span></label><textarea id="pk-addr" rows="2" placeholder="${MB.esc(o.addressHint || "e.g. Lot 7 Phase 5, Centennial 2, near the basketball court")}">${MB.esc(o.address)}</textarea>` : ""}<button type="button" class="btn block" id="pk-save">${MB.esc(o.saveText || "Save this place")}</button></div>`;
    document.body.appendChild(ov);
    const close = () => { try { ov.parentNode && ov.parentNode.removeChild(ov); } catch (e) {} document.removeEventListener("keydown", esc); };
    const esc = (e) => { if (e.key === "Escape") close(); };
    document.addEventListener("keydown", esc);
    ov.querySelector(".pk-x").onclick = close;
    // messages are shown inside this screen (the normal toast would be hidden behind it)
    const msg = ov.querySelector("#pk-msg");
    const say = (html, bad) => { msg.classList.remove("hide"); msg.classList.toggle("bad", !!bad); msg.innerHTML = html; };
    const unsay = () => { msg.classList.add("hide"); msg.innerHTML = ""; };
    try { await MB.loadLeaflet(); } catch (e) { MB.toast("The map could not load. Check your internet and try again.", true); close(); return; }
    const box = ov.querySelector(".pk-map"); const start = o.lat && o.lng ? [o.lat, o.lng] : MB.cityCenter(o.city);
    const MINZ = 14;   // about 3 km across on a phone; the exact house is then set with the address
    const map = L.map(box, { zoomControl: true, attributionControl: true, center: start, zoom: o.lat && o.lng ? 17 : 15 });
    map.invalidateSize(); map.setView(start, o.lat && o.lng ? 17 : 15);
    L.tileLayer("https://tile.openstreetmap.org/{z}/{x}/{y}.png", { maxZoom: 19, attribution: "© OpenStreetMap" }).addTo(map);
    const ld = ov.querySelector(".pk-load"); if (ld) ld.style.display = "none";
    setTimeout(() => { map.invalidateSize(); map.setView(map.getCenter(), map.getZoom()); }, 150);
    const saveBtn = ov.querySelector("#pk-save");
    // after every move: too wide? too far from the therapist?
    let tok = 0, blocked = false;
    const refresh = async () => {
      const my = ++tok, c = map.getCenter();
      if (map.getZoom() < MINZ) { blocked = true; say("🔍 Zoom in a little more (tap <b>+</b>) so the pin is on your place.", true); return; }
      if (!o.check) { blocked = false; unsay(); return; }
      let r = null; try { r = await o.check(Number(c.lat.toFixed(6)), Number(c.lng.toFixed(6))); } catch (x) {}
      if (my !== tok) return;
      blocked = !!(r && r.bad);
      if (!r || !r.text) unsay();
      else say(r.text + (r.bad && o.onNear ? ` <div style="margin-top:8px"><button type="button" class="btn sm" id="pk-near">Find therapists near me</button></div>` : ""), !!r.bad);
      const nb = ov.querySelector("#pk-near"); if (nb) nb.onclick = () => { const cc = map.getCenter(); close(); o.onNear(Number(cc.lat.toFixed(6)), Number(cc.lng.toFixed(6))); };
    };
    let tm = null; map.on("moveend", () => { clearTimeout(tm); tm = setTimeout(refresh, 250); });
    refresh();
    // use the phone's GPS if it works; if not, say so here
    ov.querySelector("#pk-me").onclick = (e) => {
      if (!navigator.geolocation) return say("Location is not available on this phone. Search for your place or move the map by hand.", true);
      const b = e.target; b.disabled = true; say("Finding you…");
      navigator.geolocation.getCurrentPosition((p) => { b.disabled = false; map.setView([p.coords.latitude, p.coords.longitude], 17); },
        () => { b.disabled = false; say("We could not get your location. Search for your place or move the map by hand.", true); }, { enableHighAccuracy: true, timeout: 10000 });
    };
    // search a place name or street (OpenStreetMap search, Philippines first)
    const res = ov.querySelector("#pk-res"), qi = ov.querySelector("#pk-q");
    const find = async (q, withCity) => {
      const full = withCity && o.city && !q.toLowerCase().includes(String(o.city).toLowerCase()) ? q + ", " + o.city : q;
      const r = await fetch("https://nominatim.openstreetmap.org/search?format=jsonv2&limit=6&countrycodes=ph&q=" + encodeURIComponent(full), { headers: { Accept: "application/json" } });
      return r.ok ? r.json() : [];
    };
    ov.querySelector(".pk-search").onsubmit = async (e) => {
      e.preventDefault(); const q = qi.value.trim(); if (q.length < 3) { say("Type at least 3 letters to search.", true); return; }
      const go = ov.querySelector("#pk-go"); go.disabled = true; res.classList.remove("hide"); res.innerHTML = `<div class="pk-r muted">Searching…</div>`;
      try {
        let list = await find(q, true); if (!list.length) list = await find(q, false);
        res.innerHTML = list.length ? list.map((x, i) => `<button type="button" class="pk-r" data-i="${i}">${MB.esc(String(x.display_name || "").split(", ").slice(0, 4).join(", "))}</button>`).join("") : `<div class="pk-r muted">Nothing found. Try another word, or move the map by hand.</div>`;
        res._list = list;
      } catch (x) { res.innerHTML = `<div class="pk-r muted">Search is not available right now. Move the map by hand.</div>`; }
      go.disabled = false;
    };
    res.onclick = (e) => { const b = e.target.closest("[data-i]"); if (!b) return; const x = (res._list || [])[Number(b.dataset.i)]; if (!x) return;
      map.setView([Number(x.lat), Number(x.lng || x.lon)], 17); res.classList.add("hide"); qi.blur(); };
    saveBtn.onclick = (e) => MB.busy(e.target, async () => {
      const c = map.getCenter();
      if (map.getZoom() < MINZ) { say("🔍 Zoom in a little more (tap <b>+</b>) so the pin is on your place.", true); return; }
      if (blocked) { msg.scrollIntoView({ block: "nearest" }); return; }
      let addr = "";
      if (askAddr) { addr = ov.querySelector("#pk-addr").value.trim(); if (addr.length < 8) { say("Please type your address (house/unit no., street, barangay) under the map.", true); ov.querySelector("#pk-addr").focus(); return; } }
      try { await o.onSave(Number(c.lat.toFixed(6)), Number(c.lng.toFixed(6)), addr); } catch (x) { say(MB.esc((x && x.message) || "Could not save. Please try again."), true); return; }
      close();
    }).catch(() => {});
  };
  // clean line icons for setting rows (no emoji)
  const ln = (d) => `<svg viewBox="0 0 24 24" width="24" height="24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${d}</svg>`;
  MB.li = {
    therapist: ln('<circle cx="12" cy="7" r="3.5"/><path d="M5 21v-1.5A5.5 5.5 0 0 1 10.5 14h3a5.5 5.5 0 0 1 5.5 5.5V21"/><path d="M12 14v4M10 16h4"/>'),
    spa: ln('<path d="M12 4c2 2.5 2.6 5.5 0 9-2.6-3.5-2-6.5 0-9z"/><path d="M12 13c-1-3.2-3.6-5.3-7-5.6 0 3.8 3 6 7 5.6zM12 13c1-3.2 3.6-5.3 7-5.6 0 3.8-3 6-7 5.6z"/><path d="M4 17c2.5 2 5.2 3 8 3s5.5-1 8-3"/>'),
    bell: ln('<path d="M6 16V11a6 6 0 0 1 12 0v5l1.5 2h-15z"/><path d="M10 20a2 2 0 0 0 4 0"/>'),
    star: ln('<path d="M12 3.5l2.6 5.3 5.9.9-4.3 4.1 1 5.8-5.2-2.8-5.2 2.8 1-5.8-4.3-4.1 5.9-.9z"/>'),
    help: ln('<path d="M4 13v-1a8 8 0 0 1 16 0v1"/><rect x="3" y="13" width="4" height="6" rx="1.5"/><rect x="17" y="13" width="4" height="6" rx="1.5"/><path d="M19 19c0 1.5-2 2-5 2"/>'),
    phone: ln('<path d="M5 4h4l2 5-2.5 1.5a11 11 0 0 0 5 5L15 13l5 2v4a2 2 0 0 1-2 2A16 16 0 0 1 3 6a2 2 0 0 1 2-2z"/>'),
    mail: ln('<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 7l9 6 9-6"/>'),
    trash: ln('<path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/>'),
  };
  // more line icons + page header (used by the therapist app)
  MB.ic = {
    back: ln('<path d="M15 5l-7 7 7 7"/>'), chev: ln('<path d="M9 5l7 7-7 7"/>'),
    user: ln('<circle cx="12" cy="8" r="4"/><path d="M4 21c0-4 4-7 8-7s8 3 8 7"/>'),
    phone: ln('<path d="M5 4h4l2 5-2.5 1.5a11 11 0 0 0 5 5L15 13l5 2v4a2 2 0 0 1-2 2A16 16 0 0 1 3 6a2 2 0 0 1 2-2z"/>'),
    chat: ln('<path d="M4 5h16v11H9l-5 4z"/><path d="M8 9h8M8 12h5"/>'),
    cal: ln('<rect x="3" y="5" width="18" height="16" rx="2.5"/><path d="M3 10h18M8 3v4M16 3v4"/>'),
    clock: ln('<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>'),
    pin: ln('<path d="M12 22s7-7 7-12a7 7 0 0 0-14 0c0 5 7 12 7 12z"/><circle cx="12" cy="10" r="2.5"/>'),
    note: ln('<path d="M6 3h9l4 4v14H6z"/><path d="M9 11h7M9 15h7"/>'),
    wallet: ln('<rect x="3" y="6" width="18" height="14" rx="3"/><path d="M3 10h18M16 15h2"/>'),
    list: ln('<path d="M8 6h12M8 12h12M8 18h12M4 6h.01M4 12h.01M4 18h.01"/>'),
    spa: ln('<path d="M12 4c2 2.5 2.6 5.5 0 9-2.6-3.5-2-6.5 0-9z"/><path d="M12 13c-1-3.2-3.6-5.3-7-5.6 0 3.8 3 6 7 5.6zM12 13c1-3.2 3.6-5.3 7-5.6 0 3.8-3 6-7 5.6z"/><path d="M4 17c2.5 2 5.2 3 8 3s5.5-1 8-3"/>'),
    tag: ln('<path d="M3 12V4h8l9 9-8 8z"/><circle cx="7.5" cy="8.5" r="1.3"/>'),
    help: ln('<path d="M4 13v-1a8 8 0 0 1 16 0v1"/><rect x="3" y="13" width="4" height="6" rx="1.5"/><rect x="17" y="13" width="4" height="6" rx="1.5"/><path d="M19 19c0 1.5-2 2-5 2"/>'),
    shield: ln('<path d="M12 3l8 3v6c0 4.5-3.2 7.8-8 9-4.8-1.2-8-4.5-8-9V6z"/><path d="M8.5 12l2.5 2.5L16 9.5"/>'),
    doc: ln('<path d="M6 3h9l4 4v14H6z"/><path d="M14 3v5h5M9 13h7M9 17h5"/>'),
    camera: ln('<path d="M4 8h3l2-3h6l2 3h3v11H4z"/><circle cx="12" cy="13" r="3.5"/>'),
    gear: ln('<circle cx="12" cy="12" r="3"/><path d="M12 2v3M12 19v3M2 12h3M19 12h3M4.9 4.9l2.1 2.1M17 17l2.1 2.1M4.9 19.1L7 17M17 7l2.1-2.1"/>'),
    key: ln('<circle cx="8" cy="15" r="4"/><path d="M11 12l9-9M16 7l3 3"/>'),
    out: ln('<path d="M10 4H5a1 1 0 0 0-1 1v14a1 1 0 0 0 1 1h5"/><path d="M15 8l5 4-5 4M20 12H9"/>'),
    trash: ln('<path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3"/>'),
    plus: ln('<path d="M12 5v14M5 12h14"/>'),
    gift: ln('<rect x="3" y="9" width="18" height="12" rx="2"/><path d="M12 9v12M3 13h18M12 9c-2-4-6-3-5 0 .6 1.7 3 1.7 5 0zM12 9c2-4 6-3 5 0-.6 1.7-3 1.7-5 0z"/>'),
    star: ln('<path d="M12 3.5l2.6 5.3 5.9.9-4.3 4.1 1 5.8-5.2-2.8-5.2 2.8 1-5.8-4.3-4.1 5.9-.9z"/>'),
    bars: ln('<path d="M5 20V10M12 20V4M19 20v-7"/>'),
    mail: ln('<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 7l9 6 9-6"/>'),
    bell: ln('<path d="M6 16V11a6 6 0 0 1 12 0v5l1.5 2h-15z"/><path d="M10 20a2 2 0 0 0 4 0"/>'),
    check: ln('<path d="M5 12.5l4.5 4.5L19 7.5"/>'),
  };
  MB.pgHead = (title, back, right) => `<div class="pghead"><a class="pgback" href="${back}" aria-label="Back">${MB.ic.back}</a><h1>${MB.esc(title)}</h1>${right || ""}</div>`;
  // a card row: round green icon, title + subtitle, optional button on the right
  MB.setRow = (icon, title, sub, right, attrs) => `<div class="card set-row" ${attrs || ""}><span class="set-ic">${MB.li[icon] || ""}</span><div class="grow"><b>${title}</b>${sub ? `<div class="small muted">${sub}</div>` : ""}</div>${right || ""}</div>`;
  MB.DAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  MB.STATUS = {
    awaiting_payment: "Waiting for payment", pending: "Waiting for therapist", confirmed: "Confirmed", on_the_way: "Therapist on the way",
    in_progress: "In progress", completed: "Completed", cancelled: "Cancelled", declined: "Not accepted"
  };
  MB.ACTIVE = ["awaiting_payment", "pending", "confirmed", "on_the_way", "in_progress"];
  MB.PLACEHOLDER = "data:image/svg+xml;utf8," + encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#2FAE62"/><stop offset="1" stop-color="#0A4A2A"/></linearGradient></defs>' +
    '<rect width="100" height="100" fill="url(#g)"/><circle cx="50" cy="39" r="17" fill="#fff" fill-opacity=".92"/><path d="M17 96c4-21 18-31 33-31s29 10 33 31" fill="#fff" fill-opacity=".92"/>' +
    '<path d="M74 14c-10 1-16 8-15 18 9 0 16-7 15-18z" fill="#FCD1D7"/><path d="M59 32c3-6 8-11 14-15" stroke="#0A4A2A" stroke-width="1.6" fill="none"/></svg>');
  // photo for a massage type (photos from the Mira Wellness design)
  MB.typeImages = {};
  MB.setTypeImages = (types) => { (types || []).forEach((t) => { if (t && t.image_url) MB.typeImages[String(t.name).toLowerCase().trim()] = t.image_url; }); };
  MB.typeImg = (name) => {
    const n = String(name || "").toLowerCase();
    if (MB.typeImages[n.trim()]) return MB.typeImages[n.trim()];   // photo uploaded by admin
    if (n.includes("therap")) return "img/therapeutic.jpg";
    if (n.includes("lymph")) return "img/lymphatic.jpg";
    if (n.includes("natal") || n.includes("pregnan")) return "img/prenatal.jpg";
    if (n.includes("swed")) return "img/swedish.jpg";
    if (n.includes("stone")) return "img/stones.jpg";
    if (n.includes("thai")) return "img/woman.jpg";
    if (n.includes("shiatsu") || n.includes("deep")) return "img/shiatsu.jpg";
    if (n.includes("foot") || n.includes("reflex")) return "img/foot.jpg";
    return "img/relax.jpg";
  };
  // round icons for massage types (home screen)
  MB.typeIcon = (name) => {
    const n = String(name || "").toLowerCase(), w = (d) => `<svg width="28" height="28" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${d}</svg>`;
    if (n === "*all") return w('<path d="M12 4c2.5 2.8 3 6 0 10-3-4-2.5-7.2 0-10z"/><path d="M12 14c-1-3.5-3.8-6-7.5-6.5 0 4 3 6.5 7.5 6.5z"/><path d="M12 14c1-3.5 3.8-6 7.5-6.5 0 4-3 6.5-7.5 6.5z"/><path d="M6 18h12"/>');
    if (n === "*more") return w('<circle cx="6" cy="12" r="1.3" fill="currentColor"/><circle cx="12" cy="12" r="1.3" fill="currentColor"/><circle cx="18" cy="12" r="1.3" fill="currentColor"/>');
    if (n.includes("swed") || n.includes("deep")) return w('<circle cx="6.5" cy="9" r="2"/><path d="M3 15h18"/><path d="M5 15c1.5-2 3.5-2.5 6-2.2l4 .5c1.8.2 3 .8 4 1.7"/><path d="M14 4l1.5 4.5M17 4.5l.8 4"/>');
    if (n.includes("shiatsu") || n.includes("stone")) return w('<ellipse cx="12" cy="18" rx="7" ry="2.5"/><ellipse cx="12" cy="12.5" rx="5" ry="2"/><ellipse cx="12" cy="7.5" rx="3.2" ry="1.6"/>');
    if (n.includes("foot") || n.includes("reflex")) return w('<path d="M8 21c-2 0-3-2-2.5-5S7 9 7 6s1.5-3.5 3-3 2 2.5 2 5 1 6-.5 9.5S10 21 8 21z"/><circle cx="15" cy="5" r="1.1"/><circle cx="17.5" cy="7" r="1"/><circle cx="19" cy="9.8" r=".9"/>');
    if (n.includes("therap")) return w('<path d="M12 3v18"/><path d="M8 6h8M8.5 10h7M9 14h6M10 18h4"/>');
    if (n.includes("lymph")) return w('<path d="M12 3c3 4 5 6.5 5 9.5a5 5 0 0 1-10 0C7 9.5 9 7 12 3z"/><path d="M10 13.5a2 2 0 0 0 2 2"/>');
    if (n.includes("natal") || n.includes("pregnan")) return w('<circle cx="11" cy="5" r="2.2"/><path d="M11 8.5c-2.3 1.5-3 4.5-2 8.5v4M11 8.5c3.5.5 6 3.5 5.5 7-.3 2.2-2 3.5-4.5 3.5"/>');
    if (n.includes("hilot")) return w('<path d="M7 20c-2-3-2.5-7 0-11l2-3"/><path d="M9 6v8M12 4.5v9M15 5.5v8"/><path d="M17.5 9c1.5 2 1.5 5-1 8.5-1.2 1.7-3 2.5-5 2.5"/>');
    return w('<path d="M12 4c2.5 2.8 3 6 0 10-3-4-2.5-7.2 0-10z"/><path d="M12 14c-1-3.5-3.8-6-7.5-6.5 0 4 3 6.5 7.5 6.5z"/><path d="M12 14c1-3.5 3.8-6 7.5-6.5 0 4-3 6.5-7.5 6.5z"/><path d="M6 18h12"/>');
  };
  MB.LOTUS_GREEN = '<svg width="72" height="60" viewBox="0 0 64 54" fill="#E5F3E9" stroke="#2FAE62" stroke-width="2.2" stroke-linejoin="round"><path d="M32 6c7 8 9 18 0 30-9-12-7-22 0-30z"/><path d="M32 36c-3-11-11-19-22-20 0 12 9 20 22 20z"/><path d="M32 36c3-11 11-19 22-20 0 12-9 20-22 20z"/><path d="M14 46h36" stroke-linecap="round" fill="none"/></svg>';
  MB.LOTUS = '<svg width="64" height="54" viewBox="0 0 64 54" fill="none" stroke="#F2C14E" stroke-width="2.4" stroke-linejoin="round"><path d="M32 6c7 8 9 18 0 30-9-12-7-22 0-30z"/><path d="M32 36c-3-11-11-19-22-20 0 12 9 20 22 20z"/><path d="M32 36c3-11 11-19 22-20 0 12-9 20-22 20z"/><path d="M32 36C25 29 14 27 4 30c6 7 17 9 28 6z"/><path d="M32 36c7-7 18-9 28-6-6 7-17 9-28 6z"/><path d="M14 46h36" stroke-linecap="round"/></svg>';

  // ---------- app mode: one app, two modes (customer / therapist) ----------
  MB.getMode = () => { try { return localStorage.getItem("mb_mode") || ""; } catch (e) { return ""; } };
  MB.setMode = (m) => { try { localStorage.setItem("mb_mode", m); } catch (e) {} };
  MB.switchTo = (m, hash) => {
    MB.setMode(m);
    location.href = (m === "therapist" ? "therapist.html" : m === "spa" ? "spa.html" : "./") + (hash ? "#" + hash : "");
  };

  // "I own a spa" buttons (class spa-only hide): shown only while admin has the Spa Partner feature ON
  MB.spaOnly = () => { if (MB.configured) MB.rpc("mb_spa_on", {}, { quiet: true }).then((on) => { if (on === true) document.querySelectorAll(".spa-only").forEach((x) => x.classList.remove("hide")); }).catch(() => {}); };
  document.addEventListener("click", (e) => { if (e.target.closest("[data-to-spa]")) MB.switchTo("spa"); });

  // ---------- small helpers ----------
  MB.$ = (s, el) => (el || document).querySelector(s);
  MB.$$ = (s, el) => Array.from((el || document).querySelectorAll(s));
  MB.esc = (v) => String(v == null ? "" : v).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  MB.peso = (n) => "₱" + (Math.round(Number(n || 0) * 100) / 100).toLocaleString("en-PH", Math.round(Number(n || 0) * 100) % 100 ? { minimumFractionDigits: 2 } : {});
  const TZ = "Asia/Manila";
  MB.fmtWhen = (iso) => new Date(iso).toLocaleString("en-PH", { timeZone: TZ, weekday: "short", day: "numeric", month: "short", hour: "numeric", minute: "2-digit" });
  MB.fmtTime = (iso) => new Date(iso).toLocaleTimeString("en-PH", { timeZone: TZ, hour: "numeric", minute: "2-digit" });
  MB.fmtDate = (iso) => new Date(iso).toLocaleDateString("en-PH", { timeZone: TZ, day: "numeric", month: "short", year: "numeric" });
  MB.ago = (iso) => {
    const s = (Date.now() - new Date(iso).getTime()) / 1000;
    if (s < 60) return "just now"; if (s < 3600) return Math.floor(s / 60) + " min ago";
    if (s < 86400) return Math.floor(s / 3600) + " h ago"; return MB.fmtDate(iso);
  };
  // "YYYY-MM-DD" for today + n days, in Manila time
  MB.manilaDate = (n) => {
    const d = new Date(Date.now() + (n || 0) * 86400000);
    return d.toLocaleDateString("en-CA", { timeZone: TZ });
  };
  MB.dateParts = (ymd) => {
    const d = new Date(ymd + "T12:00:00+08:00");
    return { dow: d.toLocaleDateString("en-PH", { timeZone: TZ, weekday: "short" }), day: d.getUTCDate(),
      mon: d.toLocaleDateString("en-PH", { timeZone: TZ, month: "short" }) };
  };
  MB.stars = (r) => { const n = Math.round(Number(r || 0)); return "★★★★★".slice(0, n) + "☆☆☆☆☆".slice(0, 5 - n); };
  MB.badge = (st, label) => `<span class="badge ${MB.esc(st)}">${MB.esc(label || MB.STATUS[st] || st)}</span>`;
  MB.time12 = (hhmm) => { const [h, m] = hhmm.split(":").map(Number); return ((h % 12) || 12) + (m ? ":" + String(m).padStart(2, "0") : "") + (h < 12 ? " AM" : " PM"); };
  MB.phPhone = (v) => { // to +63XXXXXXXXXX
    let d = String(v || "").replace(/\D/g, "");
    if (d.startsWith("0")) d = "63" + d.slice(1);
    else if (d.length === 10 && d.startsWith("9")) d = "63" + d;
    return d ? "+" + d : "";
  };
  MB.errMsg = (e) => {
    const m = (e && (e.message || e.error_description || e.msg)) || String(e || "Something went wrong.");
    if (/Failed to fetch|NetworkError|Load failed/i.test(m)) return "No internet connection. Please try again.";
    if (/Invalid login credentials/i.test(m)) return "Wrong email or password.";
    if (/Email not confirmed/i.test(m)) return "Please confirm your email first (check your inbox).";
    if (/User already registered/i.test(m)) return "This email already has an account. Please log in.";
    return m;
  };

  // Password box with a show/hide eye button
  MB.eyeOpen = '<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/></svg>';
  MB.eyeShut = '<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 3l18 18"/><path d="M10.6 5.1A10.4 10.4 0 0 1 12 5c6.5 0 10 7 10 7a17 17 0 0 1-3.2 4.2M6.6 6.6C3.8 8.4 2 12 2 12s3.5 7 10 7c1.9 0 3.6-.6 5-1.4"/><path d="M9.9 9.9a3 3 0 0 0 4.2 4.2"/></svg>';
  MB.pwInput = (attrs) => `<div class="pw-wrap"><input type="password" ${attrs}><button type="button" class="pw-eye" aria-label="Show password">${MB.eyeOpen}</button></div>`;
  document.addEventListener("click", (e) => {
    const b = e.target.closest && e.target.closest(".pw-eye"); if (!b) return;
    e.preventDefault();
    const i = b.parentNode.querySelector("input"), show = i.type === "password";
    i.type = show ? "text" : "password";
    b.innerHTML = show ? MB.eyeShut : MB.eyeOpen;
    b.setAttribute("aria-label", show ? "Hide password" : "Show password");
  });

  let toastTimer;
  MB.toast = (msg, isErr) => {
    let t = MB.$("#mb-toast");
    if (!t) { t = document.createElement("div"); t.id = "mb-toast"; document.body.appendChild(t); }
    t.className = "toast" + (isErr ? " err" : ""); t.textContent = msg; t.style.display = "block";
    clearTimeout(toastTimer); toastTimer = setTimeout(() => (t.style.display = "none"), isErr ? 5000 : 2800);
  };

  // Call a database function. Shows the error and rethrows.
  MB.rpc = async (fn, args, opts) => {
    if (!MB.sb) throw new Error("App is not connected to the database yet (see config.js).");
    const { data, error } = await MB.sb.rpc(fn, args || {});
    if (error) { if (!(opts && opts.quiet)) MB.toast(MB.errMsg(error), true); throw error; }
    return data;
  };

  // Disable a button while an async job runs
  MB.busy = async (btn, job) => {
    if (btn) { if (btn.disabled) return; btn.disabled = true; btn.dataset.t = btn.innerHTML; btn.innerHTML = "Please wait…"; }
    try { return await job(); }
    finally { if (btn) { btn.disabled = false; btn.innerHTML = btn.dataset.t; } }
  };

  // ---------- modal ----------
  MB.modal = (title, html, onClose) => {
    MB.closeModal();
    const bg = document.createElement("div");
    bg.className = "modal-bg"; bg.id = "mb-modal";
    bg.innerHTML = `<div class="modal" role="dialog" aria-modal="true"><div class="modal-head"><h2>${MB.esc(title)}</h2><button class="x" aria-label="Close">×</button></div><div class="modal-body">${html}</div></div>`;
    bg.addEventListener("click", (e) => { if (e.target === bg || e.target.classList.contains("x")) { MB.closeModal(); onClose && onClose(); } });
    document.body.appendChild(bg);
    return MB.$(".modal-body", bg);
  };
  MB.closeModal = () => { const m = MB.$("#mb-modal"); if (m) m.remove(); };
  MB.confirm = (title, text, okLabel, danger) => new Promise((res) => {
    const body = MB.modal(title, `<p>${MB.esc(text)}</p><div class="btn-row"><button class="btn ghost" data-a="no">Back</button><button class="btn ${danger ? "danger" : ""}" data-a="yes">${MB.esc(okLabel || "Yes")}</button></div>`, () => res(false));
    body.addEventListener("click", (e) => { const a = e.target.dataset.a; if (a) { MB.closeModal(); res(a === "yes"); } });
  });
  MB.prompt = (title, text, placeholder, okLabel) => new Promise((res) => {
    const body = MB.modal(title, `<p>${MB.esc(text)}</p><textarea id="mb-pr" placeholder="${MB.esc(placeholder || "")}"></textarea><div class="btn-row" style="margin-top:12px"><button class="btn ghost" data-a="no">Back</button><button class="btn" data-a="yes">${MB.esc(okLabel || "OK")}</button></div>`, () => res(null));
    body.addEventListener("click", (e) => { const a = e.target.dataset.a; if (a) { const v = MB.$("#mb-pr").value.trim(); MB.closeModal(); res(a === "yes" ? v : null); } });
  });

  // ---------- "Report a problem" (customers and therapists; admin answers in Admin > Reports) ----------
  MB.REPORT_REASONS = {
    customer: ["Therapist was late or did not come", "Rude or improper behavior", "Safety concern", "Lost or damaged item", "Massage was not as booked", "Payment or refund", "Something else"],
    therapist: ["Rude or improper behavior", "Safety concern", "Wrong address or details", "Customer did not pay", "Payment, wallet or service fee", "Something else"]
  };
  MB.canReport = (b) => !["pending", "awaiting_payment", "declined"].includes(b.status);
  MB.reportProblem = async (role, b) => {
    const esc = MB.esc, body = MB.modal("Report a problem", `<div class="spinner"></div>`);
    const mail = `<a href="mailto:pasuyolabs@gmail.com?subject=${encodeURIComponent("Report a problem" + (b ? " · booking #" + b.id : ""))}">pasuyolabs@gmail.com</a>`;
    let old;
    try { old = await MB.rpc("mb_my_reports", { p_booking: b ? b.id : null }, { quiet: true }); }
    catch (e) { body.innerHTML = `<div class="banner">We can't open the form right now. Please email us at ${mail}${b ? ` and write your booking number <b>#${b.id}</b>` : ""}.</div>`; return; }
    const waiting = b && old.some((r) => r.status === "open");
    body.innerHTML = `<div class="banner bad small">In danger now? Call <a href="tel:911"><b>911</b></a> first.</div>
      ${b ? `<p class="small muted" style="margin:8px 0">Booking #${b.id} · ${esc(b.type_name)} · ${MB.fmtWhen(b.start_at)}</p>` : ""}
      ${waiting ? `<p class="small">We got your report and we are checking it. You will get a message here when we answer.</p>` : `
      <label for="rp-r">What happened?</label><select id="rp-r"><option value="">Choose one</option>${MB.REPORT_REASONS[role].map((x) => `<option>${esc(x)}</option>`).join("")}</select>
      <label for="rp-d">Tell us more</label><textarea id="rp-d" maxlength="1000" rows="4" placeholder="What happened, and when?"></textarea>
      <p class="small muted">Only Mira Wellness sees your report. We aim to solve it within 7 days.</p>
      <button class="btn block" id="rp-go">Send report</button>`}
      ${old.length ? `<h3 style="margin:16px 0 6px">My reports</h3>${old.map((r) => `<div class="card small" style="padding:12px"><div class="row"><b class="grow">${esc(r.reason)}</b><span class="badge ${r.status === "solved" ? "ok" : "pending"}">${r.status === "solved" ? "Solved" : "Checking"}</span></div>
        <div class="muted">${MB.fmtDate(r.created_at)}${r.booking_id ? " · booking #" + r.booking_id : ""}</div><div style="margin-top:4px;overflow-wrap:anywhere">${esc(r.details)}</div>${r.reply ? `<div class="banner info" style="margin:8px 0 0;overflow-wrap:anywhere"><b>Mira Wellness:</b> ${esc(r.reply)}</div>` : ""}</div>`).join("")}` : ""}`;
    const go = MB.$("#rp-go", body); if (!go) return;
    go.onclick = () => MB.busy(go, async () => {
      const reason = MB.$("#rp-r", body).value, details = MB.$("#rp-d", body).value.trim();
      if (!reason) return MB.toast("Please choose what happened.", true);
      if (details.length < 10) return MB.toast("Please tell us a little more.", true);
      try { await MB.rpc("mb_report_problem", { p_reason: reason, p_details: details, p_booking: b ? b.id : null, p_role: role }); } catch (e) { return; }
      MB.closeModal(); MB.toast("Report sent. We will answer you here ✅");
    });
  };

  // ---------- auth ----------
  MB.session = null;
  MB.getSession = async () => {
    if (!MB.sb) return null;
    const { data } = await MB.sb.auth.getSession();
    MB.session = data.session; return MB.session;
  };
  MB.logout = async () => {
    try { if (MB._pushToken) await MB.rpc("mb_delete_push_token", { p_token: MB._pushToken }, { quiet: true }); } catch (e) {}
    try { Object.keys(localStorage).filter((k) => k.indexOf("mb_dev_ok_") === 0).forEach((k) => localStorage.removeItem(k)); } catch (e) {}
    try { await MB.sb.auth.signOut(); } catch (e) {}
    // if the server call failed the phone may still keep the login: always forget it here too
    try { await MB.sb.auth.signOut({ scope: "local" }); } catch (e) {}
    try { Object.keys(localStorage).filter((k) => /^sb-.*-auth-token/.test(k)).forEach((k) => localStorage.removeItem(k)); } catch (e) {}
    location.hash = ""; location.reload();
  };

  // Renders the login / sign-up box into `el`. onDone() runs after a successful login.
  // "check your email" screen with a resend button (60 s between sends)
  MB.resendConfirm = async (email) => {
    const { error } = await MB.sb.auth.resend({ type: "signup", email, options: { emailRedirectTo: location.href.split("#")[0] } });
    if (error) throw error;
  };
  MB.checkEmailScreen = (el, email, notYet, onBack) => {
    el.innerHTML = `<div class="empty"><div class="big">${MB.LOTUS_GREEN}</div>
      <h2>${notYet ? "Please confirm your email" : "Check your email"}</h2>
      <p>${notYet ? "Your account is not confirmed yet. " : ""}We sent a confirmation link to <b>${MB.esc(email)}</b>. Tap it, then come back here and log in.</p>
      <div class="banner info" style="text-align:left">📬 Can't find it? Check your <b>Spam</b> or <b>Promotions</b> folder. The email may come from <b>Mira Wellness</b> or <b>Supabase Auth</b>.</div>
      <button class="btn block" id="ce-resend" type="button">📩 Resend confirmation email</button>
      <p class="small muted" id="ce-note" style="margin:8px 0 0"></p>
      <p class="center small" style="margin-top:12px"><a href="#" id="ce-back">Back to log in</a></p></div>`;
    const b = MB.$("#ce-resend", el), note = MB.$("#ce-note", el);
    let left = 0, timer = null;
    const wait = (sec) => { left = sec; b.disabled = true; clearInterval(timer);
      const tick = () => { if (left <= 0) { clearInterval(timer); b.disabled = false; b.textContent = "📩 Resend confirmation email"; return; } b.textContent = `Resend again in ${left}s`; left--; };
      tick(); timer = setInterval(tick, 1000); };
    if (!notYet) wait(60);
    b.onclick = async () => {
      if (b.disabled) return;
      b.disabled = true; b.textContent = "Sending…";
      try { await MB.resendConfirm(email); note.textContent = "✅ Sent again. Please check your inbox and spam folder."; MB.toast("Confirmation email sent 📩"); wait(60); }
      catch (err) { const m = err.message || ""; note.textContent = /rate|seconds|too many/i.test(m) ? "Please wait a minute before sending again." : MB.errMsg(err); wait(60); }
    };
    MB.$("#ce-back", el).onclick = (e) => { e.preventDefault(); clearInterval(timer); onBack && onBack(); };
  };

  MB.renderAuth = (el, opts) => {
    opts = opts || {};
    const redirect = location.href.split("#")[0];
    let mode = "login"; // login | signup | phone | forgot
    const draw = () => {
      el.innerHTML = `
        ${opts.title ? `<h2 class="center">${MB.esc(opts.title)}</h2>` : ""}
        ${opts.subtitle ? `<p class="center muted small">${MB.esc(opts.subtitle)}</p>` : ""}
        ${C.googleLogin ? `<button class="btn block google-btn" id="a-google" type="button">
          <svg width="18" height="18" viewBox="0 0 48 48"><path fill="#FFC107" d="M43.6 20.5H42V20H24v8h11.3C33.7 32.7 29.2 36 24 36c-6.6 0-12-5.4-12-12s5.4-12 12-12c3.1 0 5.8 1.2 7.9 3l5.7-5.7C34 6.1 29.3 4 24 4 12.9 4 4 12.9 4 24s8.9 20 20 20 20-8.9 20-20c0-1.3-.1-2.4-.4-3.5z"/><path fill="#FF3D00" d="m6.3 14.7 6.6 4.8C14.7 15.1 19 12 24 12c3.1 0 5.8 1.2 7.9 3l5.7-5.7C34 6.1 29.3 4 24 4 16.3 4 9.7 8.3 6.3 14.7z"/><path fill="#4CAF50" d="M24 44c5.2 0 9.9-2 13.4-5.2l-6.2-5.2C29.2 35.1 26.7 36 24 36c-5.2 0-9.6-3.3-11.3-8l-6.5 5C9.5 39.6 16.2 44 24 44z"/><path fill="#1976D2" d="M43.6 20.5H42V20H24v8h11.3c-.8 2.2-2.2 4.2-4.1 5.6l6.2 5.2C37 39.2 44 34 44 24c0-1.3-.1-2.4-.4-3.5z"/></svg>
          Continue with Google</button>` : ""}
        ${C.phoneLogin ? `<div class="tabs" style="margin-top:14px">
          <button type="button" data-m="login" class="${mode !== "phone" ? "on" : ""}">Email</button>
          <button type="button" data-m="phone" class="${mode === "phone" ? "on" : ""}">Phone</button>
        </div>` : ""}
        <form id="a-form" autocomplete="on"></form>`;
      const f = MB.$("#a-form", el);
      if (mode === "login" || mode === "signup") {
        f.innerHTML = `
          ${mode === "signup" ? `<label>Full name</label><input name="name" autocomplete="name" required minlength="2" placeholder="Juan Dela Cruz">
          <label>Mobile number</label><input name="phone" type="tel" autocomplete="tel" required placeholder="0917 123 4567">` : ""}
          <label>Email</label><input name="email" type="email" autocomplete="email" required placeholder="you@email.com">
          <label>Password</label>${MB.pwInput(`name="password" autocomplete="${mode === "signup" ? "new-password" : "current-password"}" required minlength="6" placeholder="At least 6 characters"`)}
          ${mode === "signup" ? `<label class="terms-check"><input type="checkbox" name="terms"><span>I have read and agree to the <a href="terms.html" target="_blank">Terms &amp; Conditions</a>, <a href="privacy.html" target="_blank">Privacy Policy</a> and <a href="refund.html" target="_blank">Refund &amp; Cancellation Policy</a>.</span></label>` : ""}
          <button class="btn block" style="margin-top:16px">${mode === "signup" ? "Create account" : "Log in"}</button>
          <p class="center small">${mode === "signup"
            ? `Already have an account? <a href="#" data-m="login">Log in</a>`
            : `New here? <a href="#" data-m="signup">Create an account</a> · <a href="#" data-m="forgot">Forgot password?</a><br><a href="#" data-m="resend">Didn't get the confirmation email?</a>`}</p>`;
      } else if (mode === "resend") {
        f.innerHTML = `<p class="small muted">Enter the email you signed up with. We'll send the confirmation link again.</p>
          <label>Email</label><input name="email" type="email" required placeholder="you@email.com">
          <button class="btn block" style="margin-top:16px">📩 Resend confirmation email</button>
          <p class="center small"><a href="#" data-m="login">Back to log in</a></p>`;
      } else if (mode === "forgot") {
        f.innerHTML = `<label>Email</label><input name="email" type="email" required placeholder="you@email.com">
          <button class="btn block" style="margin-top:16px">Send reset link</button>
          <p class="center small"><a href="#" data-m="login">Back to log in</a></p>`;
      } else {
        f.innerHTML = `<label>Mobile number</label><input name="phone" type="tel" required placeholder="0917 123 4567">
          <div id="a-otp" class="hide"><label>6-digit code sent by SMS</label><input name="code" inputmode="numeric" maxlength="6" placeholder="123456"></div>
          <button class="btn block" style="margin-top:16px" id="a-phone-btn">Send code</button>`;
      }
    };
    draw();
    el.addEventListener("click", async (e) => {
      const m = e.target.dataset && e.target.dataset.m;
      if (m) { e.preventDefault(); mode = m; draw(); return; }
      if (e.target.closest("#a-google")) {
        const { error } = await MB.sb.auth.signInWithOAuth({ provider: "google", options: { redirectTo: redirect, queryParams: { prompt: "select_account" } } });
        if (error) MB.toast(MB.errMsg(error), true);
      }
    });
    let otpSent = false;
    el.addEventListener("submit", async (e) => {
      e.preventDefault();
      const f = e.target, btn = MB.$("button", f) && f.querySelector("button.btn");
      const v = (n) => (f.elements[n] ? f.elements[n].value.trim() : "");
      await MB.busy(btn, async () => {
        try {
          if (mode === "login") {
            const { error } = await MB.sb.auth.signInWithPassword({ email: v("email"), password: f.elements.password.value });
            if (error && /not confirmed/i.test(error.message || "")) { const em = v("email"); MB.checkEmailScreen(el, em, true, () => { mode = "login"; draw(); }); return; }
            if (error) throw error;
          } else if (mode === "signup") {
            if (v("phone").replace(/\D/g, "").length < 10) throw new Error("Please enter a valid mobile number.");
            if (!f.elements.terms.checked) throw new Error("Please tick the box to agree to the Terms & Conditions, Privacy Policy and Refund Policy.");
            const { data, error } = await MB.sb.auth.signUp({ email: v("email"), password: f.elements.password.value,
              options: { data: { full_name: v("name"), phone: v("phone"), terms_accepted: "true", terms_version: MB.TERMS_VERSION }, emailRedirectTo: redirect } });
            if (error) throw error;
            if (!data.session) { const em = v("email"); MB.checkEmailScreen(el, em, false, () => { mode = "login"; draw(); }); return; }
          } else if (mode === "resend") {
            const em = v("email");
            await MB.resendConfirm(em);
            MB.checkEmailScreen(el, em, false, () => { mode = "login"; draw(); }); return;
          } else if (mode === "forgot") {
            const { error } = await MB.sb.auth.resetPasswordForEmail(v("email"), { redirectTo: redirect });
            if (error) throw error;
            MB.toast("Reset link sent. Please check your email."); mode = "login"; draw(); return;
          } else if (mode === "phone") {
            const phone = MB.phPhone(v("phone"));
            if (phone.length < 12) throw new Error("Please enter a valid mobile number.");
            if (!otpSent) {
              const { error } = await MB.sb.auth.signInWithOtp({ phone });
              if (error) throw error;
              otpSent = true; MB.$("#a-otp", el).classList.remove("hide"); btn.dataset.t = "Verify code"; MB.toast("Code sent by SMS.");
              return;
            }
            const { error } = await MB.sb.auth.verifyOtp({ phone, token: v("code"), type: "sms" });
            if (error) throw error;
          }
          await MB.getSession();
          opts.onDone && opts.onDone();
        } catch (err) { MB.toast(MB.errMsg(err), true); }
      });
    });
  };

  // ---------- Read Terms / Privacy / Refund / Letter INSIDE the app ----------
  // Opening them as a separate page made the app jump out and lose what the person typed.
  // Now they open on top of the current screen; Close or the phone's Back button returns.
  const DOC_PAGES = { "faq.html": "Frequently Asked Questions", "terms.html": "Terms & Conditions", "privacy.html": "Privacy Policy", "refund.html": "Refund & Cancellation", "letter-of-intent.html": "Letter of Intent", "delete-account.html": "Delete account" };
  MB.minsText = (m) => { const h = Math.floor(m / 60), r = m % 60; return [h ? h + (h === 1 ? " hour" : " hours") : "", r || !h ? r + " minutes" : ""].filter(Boolean).join(" "); };   // 60 -> "1 hour"
  MB.showDoc = async (page, part) => {
    MB.closeDoc(true);
    const wrap = document.createElement("div");
    wrap.className = "doc-sheet"; wrap.id = "mb-doc";
    wrap.innerHTML = `<div class="doc-sheet-in" role="dialog" aria-modal="true">
      <div class="doc-sheet-head"><b>${MB.esc(DOC_PAGES[page] || "Document")}</b><button class="btn sm" id="doc-close">Close</button></div>
      <div class="doc-sheet-body"><div class="spinner"></div></div>
      <div class="doc-sheet-foot"><button class="btn block" id="doc-close2">Close and go back</button></div></div>`;
    document.body.appendChild(wrap);
    document.documentElement.style.overflow = "hidden";
    try { history.pushState({ mbDoc: 1 }, "", location.href); } catch (e) {}
    const shut = () => MB.closeDoc();
    MB.$("#doc-close", wrap).onclick = shut; MB.$("#doc-close2", wrap).onclick = shut;
    const body = MB.$(".doc-sheet-body", wrap);
    try {
      const res = await fetch(page + "?v=" + MB.version, { cache: "no-cache" });
      if (!res.ok) throw new Error("HTTP " + res.status);
      const html = new DOMParser().parseFromString(await res.text(), "text/html");
      const main = html.querySelector("main.doc") || html.querySelector(".loi") || html.querySelector("main");
      main.querySelectorAll(".doc-links, .no-print, .howto, script").forEach((n) => n.remove());
      // Cloudflare hides email addresses in the page ("[email protected]") and its own script does not run in here: write them back
      const unhide = (h) => { let r = ""; for (let i = 2; i < h.length; i += 2) r += String.fromCharCode(parseInt(h.substr(i, 2), 16) ^ parseInt(h.substr(0, 2), 16)); return r; };
      main.querySelectorAll("[data-cfemail]").forEach((n) => { n.replaceWith(unhide(n.getAttribute("data-cfemail"))); });
      main.querySelectorAll('a[href*="/cdn-cgi/l/email-protection#"]').forEach((n) => { n.setAttribute("href", "mailto:" + unhide(n.getAttribute("href").split("#")[1])); });
      body.innerHTML = main.innerHTML;
      body.scrollTop = 0;
      // the live numbers from Admin > Settings (the written numbers are the fallback)
      if (body.querySelector("[data-s]")) MB.rpc("mb_public_settings", {}, { quiet: true }).then((st) => body.querySelectorAll("[data-s]").forEach((el) => {
        const v = Number(st[el.dataset.s]); if (st[el.dataset.s] != null && !isNaN(v)) el.textContent = el.dataset.mins ? MB.minsText(v) : String(el.dataset.inv ? 100 - v : v); })).catch(() => {});
      const to = part && body.querySelector("#" + part); if (to) to.scrollIntoView();   // e.g. faq.html#therapists
    } catch (e) {
      body.innerHTML = `<div class="empty">Could not open the document. Please check your internet and try again.</div>`;
    }
  };
  MB.closeDoc = (silent) => {
    const w = document.getElementById("mb-doc"); if (!w) return;
    w.remove(); document.documentElement.style.overflow = "";
    if (!silent && history.state && history.state.mbDoc) { try { history.back(); } catch (e) {} }
  };
  window.addEventListener("popstate", () => { if (document.getElementById("mb-doc")) MB.closeDoc(true); });
  // Any link to these documents (sign-up box, popups, footers, chat warning...) opens inside the app.
  document.addEventListener("click", (e) => {
    const a = e.target.closest && e.target.closest("a[href]"); if (!a) return;
    const page = (a.getAttribute("href") || "").split(/[?#]/)[0].split("/").pop();
    if (!DOC_PAGES[page]) return;
    // inside an open document, links to another document just switch to it
    e.preventDefault(); e.stopPropagation();
    MB.showDoc(page, ((a.getAttribute("href") || "").split("#")[1] || "").replace(/[^\w-]/g, ""));
  }, true);

  // ---------- Terms agreement (required for every account) ----------
  MB.TERMS_VERSION = "2026-11-22";
  // Shows the "Accept the Terms" popup. Resolves true when accepted (or when the database is not updated yet).
  MB.acceptTerms = () => new Promise((res) => {
    let done = false; const fin = (v) => { if (!done) { done = true; res(v); } };
    const body = MB.modal("Please accept our Terms", `
      <p>To use Mira Wellness, please read and agree to our rules. They protect you, our therapists and Mira Wellness.</p>
      <div class="card small" style="line-height:1.7">
        📄 <a href="terms.html" target="_blank">Terms &amp; Conditions</a><br>
        🔒 <a href="privacy.html" target="_blank">Privacy Policy</a><br>
        ↩️ <a href="refund.html" target="_blank">Refund &amp; Cancellation Policy</a> (cancellation and no-show fees)
      </div>
      <label class="terms-check"><input type="checkbox" id="tc-ok"><span>I have read and agree to the Terms &amp; Conditions, Privacy Policy and Refund &amp; Cancellation Policy.</span></label>
      <button class="btn block" id="tc-go" style="margin-top:14px">I agree</button>
      <button class="btn block ghost" id="tc-no" style="margin-top:8px">Not now</button>`, () => fin(false));
    MB.$("#tc-no", body).onclick = () => { MB.closeModal(); fin(false); };
    MB.$("#tc-go", body).onclick = (e) => MB.busy(e.target, async () => {
      if (!MB.$("#tc-ok", body).checked) return MB.toast("Please tick the box first.", true);
      try { await MB.rpc("mb_accept_terms", { p_version: MB.TERMS_VERSION }, { quiet: true }); }
      catch (err) { if (!/mb_accept_terms|schema cache|does not exist/i.test(err.message || "")) { MB.toast(MB.errMsg(err), true); return; } }
      MB.closeModal(); MB.toast("Thank you! ✅"); fin(true);
    });
  });

  MB.loginModal = (title, subtitle) => new Promise((res) => {
    const body = MB.modal("Log in", "", () => res(false));
    MB.renderAuth(body, { title, subtitle, onDone: () => { MB.closeModal(); res(true); } });
  });

  // Show "set a new password" after the reset link is opened
  if (MB.sb) MB.sb.auth.onAuthStateChange((ev, session) => {
    MB.session = session;
    if (ev === "PASSWORD_RECOVERY") {
      setTimeout(() => {
        const body = MB.modal("New password", `<label>New password</label>${MB.pwInput('id="np" minlength="6" autocomplete="new-password"')}<button class="btn block" id="np-b" style="margin-top:14px">Save password</button>`);
        MB.$("#np-b", body).onclick = (e) => MB.busy(e.target, async () => {
          const { error } = await MB.sb.auth.updateUser({ password: MB.$("#np").value });
          if (error) return MB.toast(MB.errMsg(error), true);
          MB.closeModal(); MB.toast("Password saved.");
        });
      }, 300);
    }
  });

  // ---------- photos ----------
  // Shrinks a photo on the phone before upload (saves data), returns a Blob
  MB.shrinkImage = (file, maxSide) => new Promise((res, rej) => {
    if (!file || !/^image\//.test(file.type)) return rej(new Error("Please choose a photo."));
    const img = new Image(), url = URL.createObjectURL(file);
    img.onload = () => {
      const s = Math.min(1, (maxSide || 1280) / Math.max(img.width, img.height));
      const c = document.createElement("canvas"); c.width = Math.round(img.width * s); c.height = Math.round(img.height * s);
      c.getContext("2d").drawImage(img, 0, 0, c.width, c.height); URL.revokeObjectURL(url);
      c.toBlob((b) => (b ? res(b) : rej(new Error("Could not read photo."))), "image/jpeg", 0.85);
    };
    img.onerror = () => rej(new Error("Could not read photo."));
    img.src = url;
  });
  // bucket "mb-photos" -> returns public URL; bucket "mb-docs" -> returns storage path
  MB.upload = async (bucket, file, name) => {
    const blob = await MB.shrinkImage(file, bucket === "mb-docs" ? 1600 : 1080);
    const uid = MB.session.user.id;
    const path = `${uid}/${name}-${Date.now()}.jpg`;
    // upsert must stay false: an upsert also needs read + update permission in Supabase Storage,
    // which our private rules don't give (that caused "new row violates row-level security policy").
    // Every file gets a new unique name, so nothing ever needs to be overwritten.
    const { error } = await MB.sb.storage.from(bucket).upload(path, blob, { contentType: "image/jpeg", upsert: false });
    if (error) throw new Error("Photo upload failed. Please try again. (" + (error.message || error) + ")");
    if (bucket === "mb-photos") return MB.sb.storage.from(bucket).getPublicUrl(path).data.publicUrl;
    return path;
  };

  // ---------- alert sound: a chime + the voice "Mira, Mira Wellness" + vibration (when the app is open) ----------
  MB.soundOn = () => { try { return localStorage.getItem("mb_sound") !== "0"; } catch (e) { return true; } };
  let audioCtx = null, lastDing = 0;
  const wakeAudio = () => { try { const AC = window.AudioContext || window.webkitAudioContext; if (!audioCtx && AC) audioCtx = new AC(); if (audioCtx && audioCtx.state === "suspended") audioCtx.resume(); } catch (e) {} };
  ["touchstart", "click", "keydown"].forEach((ev) => window.addEventListener(ev, wakeAudio, { passive: true }));
  // which sound? messages, new bookings, or everything else (each one is a different soft 10-second tune)
  MB.kindOf = (title) => { const t = String(title || ""); if (/message/i.test(t)) return "message";
    if (!/not accepted|cancel|no therapist|reminder|in 1 hour/i.test(t) && /new booking|booking request|open booking|therapist found|time is free|accepted|payment received|deposit received/i.test(t)) return "booking"; return "general"; };
  MB._sounds = {};
  // which sound plays for each kind: the admin's choice (Admin > Settings > Notification sounds); sounds.json is the backup
  MB._soundCfg = null;
  MB._soundFile = (id) => /^[a-z]{3,12}$/.test(String(id || "")) ? "mira-" + id + ".mp3" : "";
  MB.loadSoundCfg = () => MB._soundP || (MB._soundP = (async () => {
    try {
      const r = await MB.rpc("mb_sound_prefs", {}, { quiet: true });
      if (r && Number(r.version) > 0) { const c = { version: Number(r.version), src: "db" }; ["booking", "message", "general"].forEach((k) => { const f = MB._soundFile(r[k]); if (f) c[k] = f; }); MB._soundCfg = c; return c; }
    } catch (e) {}
    try {
      const j = await fetch("sounds.json?t=" + Date.now(), { cache: "no-store" }).then((x) => x.ok ? x.json() : null);
      if (j && typeof j === "object") { const ok = (f) => typeof f === "string" && /^[A-Za-z0-9._-]+\.(mp3|ogg)$/.test(f);
        const c = { version: Number(j.version) || 0, src: "file" }; ["booking", "message", "general"].forEach((k) => { if (ok(j[k])) c[k] = j[k]; }); MB._soundCfg = c; return c; }
    } catch (e) {}
    return null;
  })());
  if (MB.configured) MB.loadSoundCfg();
  MB.ding = (kind) => {
    kind = kind || "general";
    if (!MB.soundOn() || Date.now() - lastDing < 5000) return; lastDing = Date.now();
    try { if (navigator.vibrate) navigator.vibrate([200, 100, 200]); } catch (e) {}
    try {
      const cfg = MB._soundCfg || {};
      const file = cfg[kind] || { booking: "mira-jingle.mp3", message: "mira-message.mp3", general: "mira-general.mp3" }[kind] || "mira-general.mp3";
      if (!MB._sounds[kind] || MB._sounds[kind]._f !== file) { MB._sounds[kind] = new Audio(file + "?v=" + (cfg.version || MB.version)); MB._sounds[kind]._f = file; MB._sounds[kind].preload = "auto"; }
      const au = MB._sounds[kind]; au.currentTime = 0; au.volume = 0.8;
      const pr = au.play();
      if (pr && pr.then) { pr.catch(() => MB._dingFallback()); return; }
      return;
    } catch (e) {}
    MB._dingFallback();
  };
  MB._dingFallback = () => {
    try {
      wakeAudio();
      if (audioCtx && audioCtx.state === "running") {
        [[659, 0], [880, 0.22], [1175, 0.44], [880, 0.8], [1175, 1.02]].forEach(([f, t]) => {
          const o = audioCtx.createOscillator(), g = audioCtx.createGain(), t0 = audioCtx.currentTime + t;
          o.type = "sine"; o.frequency.value = f; g.gain.setValueAtTime(0.0001, t0); g.gain.exponentialRampToValueAtTime(0.5, t0 + 0.03); g.gain.exponentialRampToValueAtTime(0.0001, t0 + 0.45);
          o.connect(g); g.connect(audioCtx.destination); o.start(t0); o.stop(t0 + 0.5);
        });
      }
    } catch (e) {}
    try {
      if (window.speechSynthesis) setTimeout(() => { const u = new SpeechSynthesisUtterance("Mira, Mira Wellness"); u.rate = 0.95; u.volume = 1; speechSynthesis.cancel(); speechSynthesis.speak(u); }, 1500);
    } catch (e) {}
  };
  // call with the unread count each time it is refreshed: rings when it goes up
  MB.noteUnread = (n) => { const prev = MB._unreadSeen; MB._unreadSeen = Number(n) || 0; if (prev != null && MB._unreadSeen > prev) MB.ding(); };

  // ---------- notifications (in-app bell + phone push via Firebase) ----------
  MB.openNotifications = async (onChange) => {
    const body = MB.modal("Notifications", `<div class="spinner"></div>`);
    try {
      const d = await MB.rpc("mb_my_notifications");
      body.innerHTML = (MB.pushSupported() && Notification.permission !== "granted"
        ? `<div class="banner info"><b>Get alerts on your phone</b><br>Know right away about bookings.<div style="margin-top:8px"><button class="btn sm" id="n-push">Turn on notifications</button></div></div>` : "")
        + (d.items.length ? d.items.map((n) => `
          <div class="card" style="padding:12px;${n.read ? "" : "border-left:4px solid var(--brand)"}" data-link="${MB.esc(n.link)}">
            <div class="row"><b class="grow">${MB.esc(n.title)}</b><span class="small muted">${MB.ago(n.created_at)}</span></div>
            <div class="small">${MB.esc(n.body)}</div></div>`).join("")
          : `<div class="empty"><div class="big">${MB.LOTUS_GREEN}</div>No notifications yet.</div>`);
      const pb = MB.$("#n-push", body); if (pb) pb.onclick = (e) => MB.busy(e.target, () => MB.enablePush(true));
      body.addEventListener("click", (e) => {
        const c = e.target.closest("[data-link]"); if (!c || !c.dataset.link) return;
        MB.closeModal();
        const [pg, h] = c.dataset.link.split("#");
        const here = location.pathname.split("/").pop() || "index.html";
        const target = pg || here;
        if (target !== here && !(target === "index.html" && here === "")) {
          if (target === "therapist.html") MB.switchTo("therapist", h); else if (target === "index.html") MB.switchTo("customer", h); else location.href = c.dataset.link;
        } else if (h != null) location.hash = h;
      });
      if (d.unread) { await MB.rpc("mb_mark_notifications_read", {}, { quiet: true }); onChange && onChange(0); }
    } catch (e) { body.innerHTML = `<div class="empty">Could not load notifications.</div>`; }
  };

  // ---------- therapist Letter of Intent: e-signed in the app (paperless) ----------
  MB.LOI_POINTS = [
    "All information and documents I submit (valid ID, NBI Clearance, selfie with ID, certificates, photos) are true, correct and my own. I understand that false or fake documents will cause my application to be rejected or my account to be closed, and may be reported to the authorities.",
    "I join as an independent partner, not an employee of Mira Wellness. I choose my schedule and prices in the app, and I am responsible for my own transportation, massage supplies, phone, taxes and government contributions.",
    "I will provide professional, therapeutic massage only. I will never offer, request or accept any sexual service or behavior. I understand this leads to permanent removal and may be reported to the authorities.",
    "I will arrive on time, keep good personal hygiene, use clean towels, linens and oils, and respect the customer's home, privacy and belongings. I will never take anything that is not mine.",
    "I will not do a massage while under the influence of alcohol or illegal drugs, and I will refuse or stop a massage when the customer's health or my safety is at risk.",
    "I will not let anyone else use my Mira Wellness account or attend bookings for me, and I will not arrange bookings or payments outside the app with Mira Wellness customers.",
    "I understand that if I accept a booking and do not show up, or cancel too often, or receive serious complaints, my account may be suspended or permanently closed, and my pending earnings may be held while Mira Wellness investigates.",
    "I have read and agree to the Mira Wellness Terms & Conditions, Privacy Policy and Refund & Cancellation Policy, including the commission and the fee rules.",
    "I allow Mira Wellness to process my personal information and documents as described in the Privacy Policy (Data Privacy Act of 2012), including sharing my name, photo and needed details with customers for their bookings, and with the authorities when required by law."
  ];
  MB.LOI_FIELDS = [
    ["name", "Full name (as on your valid ID)", "text", true], ["address", "Home address", "text", true], ["dob", "Date of birth", "date", true],
    ["phone", "Mobile number", "tel", true], ["email", "Email used in the app", "email", true], ["years", "Years of experience as a massage therapist", "text", true],
    ["training", "Training / certificate (e.g. TESDA), if any", "text", false], ["previous", "Previous spa / clinic / employer, if any", "text", false],
    ["types", "Massage types I offer", "text", true], ["area", "Preferred city / area of service", "text", true]
  ];
  // Opens the signing screen. Resolves with the uploaded storage path (mb-docs) or null if closed.
  MB.signLetter = (prefill) => new Promise((resolve) => {
    let done = false;
    const strokes = [];
    const finish = (v) => { if (!done) { done = true; resolve(v); } };
    const body = MB.modal("Sign the Letter of Intent", `
      <div class="banner info small">No printer needed. Fill in your details, read the letter, then <b>sign with your finger</b>. It is sent to Mira Wellness automatically.</div>
      <div class="card"><h3>1. Your details</h3>
        ${MB.LOI_FIELDS.map(([k, l, t, req]) => `<label for="loi_${k}">${MB.esc(l)}${req ? "" : ' <span class="muted">(optional)</span>'}</label><input id="loi_${k}" name="mw-loi-${k}" type="${t}" autocomplete="off" value="${MB.esc((prefill || {})[k] || "")}">`).join("")}
      </div>
      <div class="card"><h3>2. Read the letter</h3>
        <div class="small" style="line-height:1.62">
          <p style="margin:6px 0 8px"><b>To: The Management, Mira Wellness</b><br>Subject: Intent to join Mira Wellness as an independent home-service massage therapist</p>
          <p>I, the undersigned, of legal age, respectfully express my intent to join Mira Wellness as an independent home-service massage therapist (partner). In applying, I declare and agree that:</p>
          <ol style="padding-left:20px;margin:0">${MB.LOI_POINTS.map((p) => `<li style="margin-bottom:8px">${MB.esc(p)}</li>`).join("")}</ol>
          <p>Thank you for considering my application. I look forward to working with Mira Wellness.</p>
        </div>
        <label class="row" style="margin:8px 0 0;align-items:flex-start;gap:10px;cursor:pointer">
          <input type="checkbox" id="loi_agree" style="width:22px;height:22px;min-height:0;flex:none;margin-top:1px;accent-color:var(--brand)">
          <span>I have read the letter and I agree to everything in it.</span></label>
      </div>
      <div class="card"><h3>3. Sign with your finger</h3>
        <div class="small muted" style="margin-bottom:8px">Sign the same way as on your valid ID.</div>
        <canvas id="loi_sig" class="sig-pad"></canvas>
        <button class="btn sm ghost" id="loi_clear" type="button" style="margin-top:8px">Clear signature</button>
      </div>
      <button class="btn block gold" id="loi_send" type="button">✍️ Submit signed letter</button>`, () => finish(null));
    const c = MB.$("#loi_sig", body), ctx = c.getContext("2d");
    const draw = (g, w, h, lw) => {
      g.lineCap = "round"; g.lineJoin = "round"; g.strokeStyle = "#0B1F5C"; g.lineWidth = lw;
      strokes.forEach((st) => { g.beginPath(); st.forEach((p, i) => { const x = p[0] * w, y = p[1] * h; if (i) g.lineTo(x, y); else { g.moveTo(x, y); g.lineTo(x + 0.1, y + 0.1); } }); g.stroke(); });
    };
    let rc;
    const size = () => { const dpr = window.devicePixelRatio || 1; rc = c.getBoundingClientRect(); c.width = Math.round(rc.width * dpr); c.height = Math.round(rc.height * dpr); ctx.setTransform(dpr, 0, 0, dpr, 0, 0); redraw(); };
    const redraw = () => { ctx.clearRect(0, 0, rc.width, rc.height); draw(ctx, rc.width, rc.height, 2.6); };
    const pt = (e) => { const b = c.getBoundingClientRect(); return [Math.min(1, Math.max(0, (e.clientX - b.left) / b.width)), Math.min(1, Math.max(0, (e.clientY - b.top) / b.height))]; };
    let cur = null;
    c.addEventListener("pointerdown", (e) => { e.preventDefault(); try { c.setPointerCapture(e.pointerId); } catch (x) {} cur = [pt(e)]; strokes.push(cur); redraw(); });
    c.addEventListener("pointermove", (e) => { if (!cur) return; e.preventDefault(); cur.push(pt(e)); redraw(); });
    ["pointerup", "pointercancel", "pointerleave"].forEach((ev) => c.addEventListener(ev, () => (cur = null)));
    setTimeout(size, 50); window.addEventListener("resize", size);
    MB.$("#loi_clear", body).onclick = () => { strokes.length = 0; redraw(); };

    // Build the signed letter as one tall picture (white page, black text)
    const makeImage = (f) => new Promise((res, rej) => {
      const W = 1240, M = 80, cv = document.createElement("canvas"); cv.width = W; cv.height = 4400;
      const g = cv.getContext("2d"); let y = M;
      g.fillStyle = "#fff"; g.fillRect(0, 0, W, cv.height); g.fillStyle = "#111"; g.textBaseline = "top";
      const font = (sz, b) => (g.font = (b ? "bold " : "") + sz + "px Arial, Helvetica, sans-serif");
      const wrap = (txt, x, maxW, lh) => { let line = ""; String(txt).split(/\s+/).forEach((w) => { const t = line ? line + " " + w : w; if (g.measureText(t).width > maxW && line) { g.fillText(line, x, y); y += lh; line = w; } else line = t; }); if (line) { g.fillText(line, x, y); y += lh; } };
      const now = new Date(), ds = now.toLocaleDateString("en-PH", { year: "numeric", month: "long", day: "numeric", timeZone: "Asia/Manila" }),
        ts = now.toLocaleString("en-PH", { timeZone: "Asia/Manila", hour12: true });
      font(40, true); g.textAlign = "center"; g.fillText("LETTER OF INTENT", W / 2, y); y += 54;
      font(24); g.fillText("Application as an independent massage therapist of Mira Wellness", W / 2, y); y += 56; g.textAlign = "left";
      g.fillText("Date: " + ds, M, y); y += 40;
      g.fillText("To: The Management, Mira Wellness (a service of PasuyoLabs)", M, y); y += 34;
      g.fillText("Subject: Intent to join Mira Wellness as an independent home-service massage therapist", M, y); y += 50;
      g.fillText("Dear Mira Wellness Management,", M, y); y += 44;
      wrap("I, the undersigned, of legal age, respectfully express my intent to join Mira Wellness as an independent home-service massage therapist (partner). My details are as follows:", M, W - 2 * M, 34); y += 12;
      MB.LOI_FIELDS.forEach(([k, l]) => {
        font(22, true); g.fillText(l.replace(/ \(.*\)$/, "").replace(/, if any$/, "") + ":", M + 20, y); font(22);
        let v = f[k] || "—"; if (k === "dob" && f[k]) { try { v = new Date(f[k] + "T00:00:00").toLocaleDateString("en-PH", { year: "numeric", month: "long", day: "numeric" }); } catch (e) {} }
        wrap(v, M + 500, W - M - 500 - M, 30); y += 4;
      });
      y += 14; font(24); g.fillText("In applying, I declare and agree that:", M, y); y += 42;
      font(21); MB.LOI_POINTS.forEach((p, i) => { g.fillText(i + 1 + ".", M + 10, y); wrap(p, M + 50, W - 2 * M - 50, 29); y += 10; });
      y += 10; font(24); wrap("Thank you for considering my application. I look forward to working with Mira Wellness.", M, W - 2 * M, 34); y += 20;
      g.fillText("Respectfully yours,", M, y); y += 20;
      const sw = 520, sh = 180; g.save(); g.translate(M, y); draw(g, sw, sh, 4); g.restore(); y += sh;
      g.fillStyle = "#111"; g.fillRect(M, y, sw, 2); y += 10; font(24, true); g.fillText(String(f.name).toUpperCase(), M, y); y += 34;
      font(20); g.fillStyle = "#444"; g.fillText("Signature over printed full name", M, y); y += 30; g.fillText("Date signed: " + ds, M, y); y += 50;
      g.fillStyle = "#E7F0EC"; g.fillRect(M - 10, y - 10, W - 2 * M + 20, 112); g.fillStyle = "#013224"; font(19);
      wrap("Signed electronically in the Mira Wellness app on " + ts + " (Philippine time). Account: " + (f.email || "") + " · Therapist ID: " + String((MB.session && MB.session.user.id) || "").slice(0, 8) + ". The therapist ticked \"I have read the letter and I agree to everything in it\" before signing.", M, W - 2 * M, 27);
      y += 30;
      const out = document.createElement("canvas"); out.width = W; out.height = y; const o = out.getContext("2d"); o.fillStyle = "#fff"; o.fillRect(0, 0, W, y); o.drawImage(cv, 0, 0);
      out.toBlob((b) => (b ? res(b) : rej(new Error("Could not create the letter. Please try again."))), "image/jpeg", 0.88);
    });

    MB.$("#loi_send", body).onclick = (e) => MB.busy(e.target, async () => {
      const f = {}; MB.LOI_FIELDS.forEach(([k]) => (f[k] = (MB.$("#loi_" + k, body).value || "").trim()));
      const miss = MB.LOI_FIELDS.filter(([k, , , req]) => req && !f[k]).map(([, l]) => l.replace(/ \(.*\)$/, ""));
      if (miss.length) return MB.toast("Please fill in: " + miss.join(", "), true);
      if (f.phone.replace(/\D/g, "").length < 10) return MB.toast("Please enter a valid mobile number.", true);
      if (!MB.$("#loi_agree", body).checked) return MB.toast('Tick "I have read the letter and I agree" first.', true);
      if (strokes.reduce((n, st) => n + st.length, 0) < 15) return MB.toast("Please sign in the white box with your finger.", true);
      try {
        const blob = await makeImage(f);
        const path = MB.session.user.id + "/letter_of_intent_signed_" + Date.now() + ".jpg";
        const { error } = await MB.sb.storage.from("mb-docs").upload(path, blob, { contentType: "image/jpeg", upsert: false });
        if (error) throw new Error("Upload failed: " + error.message);
        window.removeEventListener("resize", size);
        MB.closeModal(); finish(path);
      } catch (err) { MB.toast(MB.errMsg(err), true); }
    });
  });

  // ---------- booking chat ----------
  // Unread chat counts per booking ({bookingId: n}), or null if chat is not set up in the database yet.
  MB.loadUnread = async () => {
    try { return await MB.rpc("mb_my_unread_chats", {}, { quiet: true }); } catch (e) { return null; }
  };
  MB.chatOpenFor = (b) => ["confirmed", "on_the_way", "in_progress"].includes(b.status)
    || (b.status === "completed" && new Date(b.end_at).getTime() > Date.now() - 3 * 3600e3);
  MB.chatButton = (b, unread) => {
    if (!unread) return "";
    const n = unread[b.id] || 0;
    if (!MB.chatOpenFor(b) && !n) return "";
    return `<button class="btn sm chat-btn" data-chat="${b.id}">💬 Chat${n ? `<span class="chat-dot">${n > 9 ? "9+" : n}</span>` : ""}</button>`;
  };
  MB.openChat = async (bookingId, onClose) => {
    let lastId = 0, timer = null, data = null, sending = false;
    const close = () => { clearInterval(timer); onClose && onClose(); };
    const body = MB.modal("Chat", `<div class="chat-head small muted" id="ch-head">Loading…</div>
      <div class="chat-list" id="ch-list"><div class="spinner"></div></div>
      <div class="chat-warn small">🔒 Keep chats inside Mira Wellness. Never send money or pay outside the app.</div>
      <form class="chat-form" id="ch-form"><textarea id="ch-in" rows="1" maxlength="1000" placeholder="Type a message…"></textarea><button class="btn" id="ch-send" aria-label="Send">Send</button></form>`, close);
    const list = MB.$("#ch-list", body), form = MB.$("#ch-form", body), input = MB.$("#ch-in", body);
    const bubble = (m) => `<div class="msg ${m.sender_id === data.me ? "me" : "them"}"><div class="b">${MB.esc(m.body)}</div><div class="t">${MB.fmtTime(m.created_at)}${m.sender_id === data.me && m.read ? " · Seen" : ""}</div></div>`;
    const load = async (first) => {
      if (!document.getElementById("mb-modal") || document.visibilityState !== "visible") return;
      try {
        const d = await MB.rpc("mb_booking_messages", { p_booking: bookingId, p_after: 0 }, { quiet: !first });
        const isNew = !data || d.messages.length !== data.messages.length || JSON.stringify(d.messages.map((m) => m.read)) !== JSON.stringify(data.messages.map((m) => m.read));
        data = d;
        const other = d.me === d.customer_id ? d.therapist_name : d.me === d.therapist_id ? d.customer_name : (d.customer_name + " & " + d.therapist_name);
        MB.$("#ch-head", body).textContent = "Booking #" + bookingId + " · with " + (other || "");
        if (isNew || first) {
          list.innerHTML = d.messages.length ? d.messages.map(bubble).join("") : `<div class="empty small">No messages yet. Say hi 👋</div>`;
          list.scrollTop = list.scrollHeight;
        }
        lastId = d.messages.length ? d.messages[d.messages.length - 1].id : 0;
        form.classList.toggle("hide", !d.can_send);
        if (!d.can_send && !MB.$(".chat-closed", body)) form.insertAdjacentHTML("afterend", `<div class="chat-closed small muted center">Chat is closed for this booking.</div>`);
      } catch (e) { if (first) list.innerHTML = `<div class="empty small">${MB.esc(MB.errMsg(e))}</div>`; }
    };
    form.onsubmit = async (e) => {
      e.preventDefault();
      const text = input.value.trim(); if (!text || sending) return;
      sending = true; MB.$("#ch-send", body).disabled = true;
      try { await MB.rpc("mb_send_message", { p_booking: bookingId, p_body: text }); input.value = ""; input.style.height = ""; await load(false); }
      catch (err) {} finally { sending = false; MB.$("#ch-send", body).disabled = false; input.focus(); }
    };
    input.addEventListener("input", () => { input.style.height = "auto"; input.style.height = Math.min(120, input.scrollHeight) + "px"; });
    input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.shiftKey && window.matchMedia("(pointer:fine)").matches) { e.preventDefault(); form.requestSubmit(); } });
    await load(true);
    // check for new messages every 4 seconds, only while the chat is open on screen
    timer = setInterval(() => { if (!document.getElementById("mb-modal")) return clearInterval(timer); load(false); }, 4000);
  };

  // ---------- native Android app (Capacitor): loud alert channel, battery + alarm setup ----------
  MB.isNative = () => { try { return !!(window.Capacitor && typeof window.Capacitor.isNativePlatform === "function" && window.Capacitor.isNativePlatform()); } catch (e) { return false; } };
  // Map links open inside Mira. "Directions" opens Google Maps itself: the Android app may not show google.com
  // pages inside (they jump to an intent:// link it cannot open), so that button uses google.com without "www",
  // which is outside the app's allowNavigation list and is handed to the phone.
  MB.mapTarget = (href) => {
    let u; try { u = new URL(href); } catch (e) { return null; }
    if (u.hostname !== "www.google.com" || !u.pathname.startsWith("/maps")) return null;
    const q = (u.searchParams.get("destination") || u.searchParams.get("query") || u.searchParams.get("q") || "").trim();
    if (!q) return null;
    const pin = q.replace(/\s/g, "").match(/^(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)$/);
    return pin ? { lat: Number(pin[1]), lng: Number(pin[2]) } : { address: q };
  };
  // o: { lat, lng } for an exact pin, or { address }; getPin() may return the customer's exact pin
  MB.showMap = async (o) => {
    const ov = document.createElement("div"); ov.className = "pk-ov";
    const go = (to) => "https://google.com/maps/dir/?api=1&destination=" + encodeURIComponent(to);
    ov.innerHTML = `<div class="pk-head"><b>Map</b><button type="button" class="pk-x" aria-label="Close">✕</button></div>
      ${o.address ? `<div class="pk-hint">📍 ${MB.esc(o.address)}</div>` : ""}
      <div class="pk-map"><div class="pk-load">Loading the map…</div></div>
      <div class="pk-msg hide" role="status"></div>
      <div class="pk-foot"><a class="btn block" data-ext="1" target="_blank" rel="noopener" href="${MB.esc(go(o.lat != null ? o.lat + "," + o.lng : o.address))}">Directions in Google Maps ›</a></div>`;
    document.body.appendChild(ov);
    const close = () => { ov.remove(); document.removeEventListener("keydown", key); window.removeEventListener("hashchange", close); };
    const key = (e) => { if (e.key === "Escape") close(); };
    document.addEventListener("keydown", key); window.addEventListener("hashchange", close);
    ov.querySelector(".pk-x").onclick = close;
    const load = ov.querySelector(".pk-load"), msg = ov.querySelector(".pk-msg");
    const say = (t) => { msg.textContent = t; msg.classList.remove("hide"); };
    let pin = o.lat != null ? [o.lat, o.lng] : null;
    const exact = async () => { try { const p = o.getPin && await o.getPin(); if (p && p.has) return [Number(p.lat), Number(p.lng)]; } catch (e) {} return null; };
    const [ok, mine] = await Promise.all([MB.loadLeaflet().then(() => true, () => false), pin ? null : exact()]);
    if (!ov.isConnected) return;
    if (mine) { pin = mine; ov.querySelector("[data-ext]").href = go(pin.join(",")); }
    if (!ok) { load.textContent = "The map could not load."; say("Check your internet, or tap Directions to use Google Maps."); return; }
    let spot = pin; const city = String(o.address || "").split(",").pop().trim(), center = MB.cityCenter(city);
    if (!spot) {
      const find = async (q) => {
        const r = await fetch("https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&countrycodes=ph&q=" + encodeURIComponent(q), { headers: { Accept: "application/json" } });
        const x = r.ok ? (await r.json())[0] : null; if (!x) return null;
        const p = [Number(x.lat), Number(x.lon)];   // a match far from the booking's city is a wrong match
        return Math.hypot(p[0] - center[0], p[1] - center[1]) < 0.15 ? p : null;
      };
      const noNo = o.address.replace(/^\s*#?\d+[\w-]*\s+/, "");   // try again without the house number
      try { spot = await find(o.address); if (!spot && noNo !== o.address) spot = await find(noNo); } catch (e) {}
      if (!ov.isConnected) return;
      say(spot ? "This place was found from the address, so it may not be exact. Please check with the customer." : "We could not find this exact address, so the map shows the city only. Please check with the customer.");
    } else say("📍 This is the exact pin.");
    const map = L.map(ov.querySelector(".pk-map"), { center: spot || center, zoom: pin ? 17 : spot ? 16 : 13 });
    L.tileLayer("https://tile.openstreetmap.org/{z}/{x}/{y}.png", { maxZoom: 19, attribution: "© OpenStreetMap" }).addTo(map);
    if (spot) L.marker(spot, { icon: L.divIcon({ className: "pk-pin-ic", html: "📍", iconSize: [34, 34], iconAnchor: [17, 34] }), alt: "The place" }).addTo(map);
    load.remove(); setTimeout(() => map.invalidateSize(), 150);
  };
  document.addEventListener("click", (e) => {
    const a = e.target.closest && e.target.closest("a[href]"); if (!a || a.dataset.ext) return;
    const t = MB.mapTarget(a.href); if (!t) return;
    e.preventDefault(); e.stopPropagation();
    if (a.dataset.pin) t.getPin = () => MB.rpc("mb_th_booking_pin", { p_booking: Number(a.dataset.pin) }, { quiet: true });
    MB.showMap(t);
  }, true);
  // Mira runs on two addresses with separate logins: a link to either one opens on the address this page is on
  MB.ownLink = (l) => {
    const u = new URL(l, location.href);
    if (!/^(www\.)?(pasuyobuddy|mirawellnessph)\.com$/.test(u.hostname)) return u.href;
    if (u.hostname === "pasuyobuddy.com" && !u.pathname.startsWith("/mirawellness")) return u.href;
    return new URL("./" + u.pathname.replace(/^\/(mirawellness\/?)?/, "") + u.search + u.hash, location.href).href;
  };
  const plug = (n) => { try { return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins[n]; } catch (e) { return null; } };
  MB.pushSupported = () => MB.isNative() || !!(C.firebase && "Notification" in window && "serviceWorker" in navigator && "PushManager" in window);
  // The Android WebView has no Notification object (the web pages read Notification.permission), so give it a stand-in.
  // It mirrors the phone's real notification permission, remembered from last time and refreshed here.
  if (typeof window.Notification === "undefined") {
    const N = function () {};
    let last = "default"; try { last = localStorage.getItem("mb_nperm") || "default"; } catch (e) {}
    N.permission = last; N.requestPermission = async () => N.permission; N.__mira = true;
    window.Notification = N;
  }
  const syncNotifPerm = (p) => { try { const v = p === "granted" ? "granted" : p === "denied" ? "denied" : "default"; if (window.Notification && window.Notification.__mira) window.Notification.permission = v; localStorage.setItem("mb_nperm", v); } catch (e) {} };
  MB.nativePerm = async () => { const P = plug("PushNotifications"); if (!P) return "denied"; try { const r = (await P.checkPermissions()).receive; if (MB.isNative()) syncNotifPerm(r); return r; } catch (e) { return "denied"; } };
  if (MB.isNative()) setTimeout(() => MB.nativePerm(), 0);   // keep the stand-in in step with the phone's setting
  MB.enableNativePush = async (ask) => {
    const P = plug("PushNotifications"); if (!P || !MB.session) return false;
    try {
      let perm = (await P.checkPermissions()).receive;
      if (perm !== "granted" && ask) perm = (await P.requestPermissions()).receive;
      if (perm !== "granted") { if (!ask && !localStorage.getItem("mb_setup_done")) setTimeout(() => MB.alertSetup(true), 1500); return false; }
      if (!MB._nativeBound) {
        MB._nativeBound = true;
        P.addListener("registration", async (t) => {
          MB._pushToken = t.value;
          // app 1.61+: fetch the latest alert sounds (sounds.json) and tell the server which version this phone has
          let sv = 0; try { const A = plug("MiraAlert"); if (A && A.syncSounds) { const c = await MB.loadSoundCfg(); sv = Number((await A.syncSounds(c && c.src === "db" ? { version: c.version, booking: c.booking, message: c.message, general: c.general } : {})).version) || 0; } } catch (e) {}
          MB.rpc("mb_save_push_token", { p_token: t.value, p_platform: sv > 0 ? "android-native-s" + sv : "android-native" }, { quiet: true }).catch(() => {});
        });
        P.addListener("pushNotificationReceived", (n) => { MB.ding(MB.kindOf(n.title)); MB.toast((n.title || "") + (n.body ? ": " + n.body : "")); MB.onPushWhileOpen && MB.onPushWhileOpen(); });
        P.addListener("pushNotificationActionPerformed", (a) => { const l = a.notification && a.notification.data && a.notification.data.link; if (l) { try { location.href = MB.ownLink(l); } catch (e) {} } });
      }
      await P.register();
      if (!localStorage.getItem("mb_setup_done")) setTimeout(() => MB.alertSetup(true), 1500);
      return true;
    } catch (e) { return false; }
  };
  // "Alerts & battery" check-up: every switch that decides whether a booking can wake the phone
  MB.alertSetup = async (auto) => {
    const A = plug("MiraAlert"); if (!A) return;
    const body = MB.modal("🔔 Booking alerts", `<div class="spinner"></div>`);
    const draw = async () => {
      let s; try { s = await A.status(); } catch (e) { s = {}; }
      const perm = await MB.nativePerm(); const okN = perm === "granted" && s.notifications !== false;
      const row = (ok, ic, t, d, btns) => `<div class="card" style="padding:12px;margin:8px 0;${ok ? "border-left:4px solid var(--brand)" : "border-left:4px solid #d9822b"}"><div class="row"><b class="grow">${ic} ${t}</b><span class="small">${ok ? "✅ On" : "⚠️ Needs setup"}</span></div><div class="small muted" style="margin:4px 0 8px">${d}</div><div class="btn-row">${btns}</div></div>`;
      body.innerHTML = `<p class="small">Turn these on so a new booking <b>plays a soft tune even when your screen is off</b>. It takes 1 minute.</p>
        ${row(okN, "🔔", "1. Allow notifications", "Without this the phone cannot tell you about bookings.", `<button class="btn sm" data-sa="perm">${okN ? "Settings" : "Allow notifications"}</button>`)}
        ${row(s.channel !== false, "🔊", "2. Alert sound", "Plays a soft 10-second Jingle Bells tune once for each booking. Tap Test to hear it. Keep the sound on \"Urgent\".", `<button class="btn sm" data-sa="test">▶ Test alert</button><button class="btn sm light" data-sa="chan">Sound settings</button>`)}
        ${row(!!s.battery, "🔋", "3. Battery: don't restrict", "Your phone may put Mira Wellness to sleep to save battery and you could miss a booking. Find <b>Mira Wellness</b> in the list and choose <b>Don't optimize</b> (or Unrestricted).", `<button class="btn sm" data-sa="batt">Open battery settings</button><button class="btn sm light" data-sa="app">App battery &amp; settings</button>`)}
        ${row(!!s.dnd, "🌙", "4. Ring even in Do Not Disturb (optional)", "Allow Mira Wellness to sound even when the phone is on Do Not Disturb.", `<button class="btn sm" data-sa="dnd">Allow</button>`)}
        ${s.fullScreen === false ? row(false, "📱", "5. Show on lock screen", "Let alerts appear over the lock screen.", `<button class="btn sm" data-sa="fs">Allow</button>`) : ""}
        <button class="btn block gold" id="sa-done" style="margin-top:10px">Done</button>`;
    };
    await draw();
    body.addEventListener("click", async (e) => {
      const k = e.target.dataset && e.target.dataset.sa;
      if (e.target.id === "sa-done") { try { localStorage.setItem("mb_setup_done", "1"); } catch (er) {} MB.closeModal(); return; }
      if (!k) return;
      try {
        if (k === "perm") { const p = await MB.nativePerm(); if (p === "denied" || p === "granted") { await A.openNotificationSettings(); } else { await MB.enableNativePush(true); await draw(); } if (p === "prompt" || p === "prompt-with-rationale") await draw(); }
        else if (k === "test") await A.testAlert();
        else if (k === "chan") await A.openChannelSettings();
        else if (k === "batt") await A.openBattery();
        else if (k === "app") await A.openAppSettings();
        else if (k === "dnd") await A.openDnd();
        else if (k === "fs") await A.openFullScreen();
      } catch (er) { MB.toast("Could not open that setting. Open your phone Settings > Apps > Mira Wellness.", true); }
    });
    // come back from the phone settings: refresh the ticks
    const back = () => { if (document.visibilityState === "visible" && document.getElementById("sa-done")) draw(); };
    document.addEventListener("visibilitychange", back);
  };
  MB._swReg = null;
  MB.registerSW = async () => {
    if (!("serviceWorker" in navigator)) return null;
    try { MB._swReg = await navigator.serviceWorker.register("sw.js", { scope: "./" }); } catch (e) { MB._swReg = null; }
    return MB._swReg;
  };
  const loadScript = (src) => new Promise((res, rej) => { const s = document.createElement("script"); s.src = src; s.onload = res; s.onerror = rej; document.head.appendChild(s); });
  // ask=true: show the phone's permission popup. ask=false: only refresh the token if already allowed.
  MB.enablePush = async (ask) => {
    if (MB.isNative()) return MB.enableNativePush(ask);
    if (!MB.pushSupported() || !MB.session) return false;
    try {
      if (Notification.permission === "denied") { if (ask) MB.toast("Notifications are blocked. Allow them in your browser settings.", true); return false; }
      if (Notification.permission !== "granted") {
        if (!ask) return false;
        if ((await Notification.requestPermission()) !== "granted") return false;
      }
      const reg = MB._swReg || (await MB.registerSW()) || (await navigator.serviceWorker.ready);
      if (!window.firebase || !window.firebase.messaging) {
        await loadScript("https://www.gstatic.com/firebasejs/10.14.1/firebase-app-compat.js");
        await loadScript("https://www.gstatic.com/firebasejs/10.14.1/firebase-messaging-compat.js");
      }
      if (!firebase.apps.length) firebase.initializeApp(C.firebase);
      const messaging = firebase.messaging();
      const token = await messaging.getToken({ vapidKey: C.firebase.vapidKey, serviceWorkerRegistration: reg });
      if (!token) return false;
      MB._pushToken = token;
      await MB.rpc("mb_save_push_token", { p_token: token, p_platform: /Android/i.test(navigator.userAgent) ? "android" : /iPhone|iPad/i.test(navigator.userAgent) ? "ios" : "web" }, { quiet: true });
      // when the app is open, show the alert as a toast instead
      messaging.onMessage((p) => { const n = p.notification || p.data || {}; MB.ding(MB.kindOf(n.title)); MB.toast((n.title || "") + (n.body ? ": " + n.body : "")); MB.onPushWhileOpen && MB.onPushWhileOpen(); });
      if (ask) MB.toast("Notifications are on ✅");
      return true;
    } catch (e) { if (ask) MB.toast("Could not turn on notifications: " + MB.errMsg(e), true); return false; }
  };

  MB.setupBanner = () => MB.configured ? "" :
    `<div class="banner bad"><b>Not connected yet.</b> Open <code>massage/config.js</code> and paste your Supabase Project URL and anon key.</div>`;

  // refresh data when the app comes back on screen (no background polling = no battery drain)
  MB.onResume = (fn) => {
    let last = Date.now();
    document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible" && Date.now() - last > 15000) { last = Date.now(); fn(); } });
  };

  MB.icons = {
    home: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 10.5 12 3l9 7.5V20a1 1 0 0 1-1 1h-5v-6H9v6H4a1 1 0 0 1-1-1z"/></svg>',
    cal: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="16" rx="2"/><path d="M16 3v4M8 3v4M3 10h18"/></svg>',
    user: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="8" r="4"/><path d="M4 21c1.5-4 4.5-6 8-6s6.5 2 8 6"/></svg>',
    bell: '<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 8a6 6 0 1 1 12 0c0 7 3 9 3 9H3s3-2 3-9"/><path d="M10.3 21a1.9 1.9 0 0 0 3.4 0"/></svg>',
    clock: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg>',
    list: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M8 6h13M8 12h13M8 18h13M3 6h.01M3 12h.01M3 18h.01"/></svg>',
    peso: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M7 21V3h6a5 5 0 0 1 0 10H7M4 7h16M4 10h16"/></svg>',
    leaf: '<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="#0F5A45" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M11 20A7 7 0 0 1 4 13c0-5 4-9 16-9 0 12-4 16-9 16z"/><path d="M4 20c4-4 7-6 11-8"/></svg>',
    gear: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/></svg>'
  };
  // ---- new version check: when the page comes back to the screen (or every 3 min), refresh by itself if a newer version was published ----
  (function () {
    let busy = false;
    async function check() {
      if (busy || !navigator.onLine) return; busy = true;
      try {
        const r = await fetch("config.js?nc=" + Date.now(), { cache: "no-store" }), t = await r.text();
        const m = /appVersion\s*:\s*"([^"]+)"/.exec(t);
        if (m && m[1] !== MB.version) {
          const ae = document.activeElement, typing = ae && /^(INPUT|TEXTAREA|SELECT)$/.test(ae.tagName);
          let done = false; try { done = !!sessionStorage.getItem("mb_reloaded_" + m[1]); } catch (e) {}
          if (!typing && !done) { try { sessionStorage.setItem("mb_reloaded_" + m[1], "1"); } catch (e) {} location.reload(); }
          else if (!document.getElementById("mb-upd")) {
            const b = document.createElement("div"); b.id = "mb-upd";
            b.style.cssText = "position:fixed;left:12px;right:12px;bottom:80px;z-index:9999;background:#0F5A45;color:#fff;padding:12px 14px;border-radius:14px;font-size:14px;text-align:center;box-shadow:0 4px 16px rgba(0,0,0,.25)";
            b.textContent = "✨ New version ready. Tap here to refresh."; b.onclick = () => location.reload(); document.body.appendChild(b);
          }
        }
      } catch (e) { /* offline: try again later */ }
      busy = false;
    }
    document.addEventListener("visibilitychange", () => { if (!document.hidden) check(); });
    setInterval(() => { if (!document.hidden) check(); }, 180000);
  })();
})();
