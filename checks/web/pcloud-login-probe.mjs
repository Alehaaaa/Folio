// Which fields pCloud's "login" wants before it checks the password: a made-up
// account, adding each field pCloud asks for, until it answers 2000 "Log in failed".
const guesses = { os: "0", osversion: "1", appversion: "1.0", clientid: "folio-web", device: "Folio Web", deviceid: "Folio Web, Browser, web" };
for (const host of ["eapi.pcloud.com", "api.pcloud.com"]) {
  const fields = { getauth: "1", logout: "1", username: "nobody@example.com", password: "wrongpass1", device: "Folio Web", deviceid: "0123456789abcdef0123456789abcdef" };
  for (let i = 0; i < 10; i++) {
    const form = new FormData();
    for (const [k, v] of Object.entries(fields)) form.append(k, v);
    const j = await (await fetch(`https://${host}/login`, { method: "POST", body: form, headers: { Origin: "https://alehaaaa.github.io" } })).json();
    console.log(`${host} [${Object.keys(fields).filter((k) => !["username", "password"].includes(k)).join(",")}] → ${j.result} ${j.error || ""}`);
    const m = /provide '([^']+)'/.exec(j.error || "");
    if (!m) break;
    fields[m[1]] = guesses[m[1]] ?? "1";
  }
  // The same with os=4 / 7, in case 0 is refused later.
}
