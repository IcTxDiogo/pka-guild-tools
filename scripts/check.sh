#!/usr/bin/env bash
# Gate único pré-push (local, sem dependências novas): sintaxe ESM + aceites
# de medalhas/dados + HTTP 200/content-type via servidor temporário.
# Uso: ./scripts/check.sh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail() { echo "FAIL: $*" >&2; exit 1; }

command -v node >/dev/null 2>&1 || fail "node não encontrado no PATH"
command -v python3 >/dev/null 2>&1 || fail "python3 não encontrado no PATH"
command -v curl >/dev/null 2>&1 || fail "curl não encontrado no PATH"

INVENTORY=""
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  [ -n "$INVENTORY" ] && rm -f "$INVENTORY"
  return 0
}
trap cleanup EXIT INT TERM
INVENTORY="$(mktemp)"

echo "== 1/3 sintaxe ESM (node --input-type=module --check) =="
mapfile -t js_files < <(find assets/js -type f -name '*.js' | LC_ALL=C sort)
[ "${#js_files[@]}" -gt 0 ] || fail "nenhum JS em assets/js/"
for f in "${js_files[@]}"; do
  node --input-type=module --check < "$f" || fail "sintaxe ESM inválida: $f"
  echo "ok sintaxe: $f"
done

echo "== 2/3 aceites de medalhas, dados e rede =="
CHECK_INVENTORY="$INVENTORY" node --input-type=module - <<'NODE'
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const failures = [];
const check = (cond, msg) => { if (!cond) failures.push(msg); };
const readJson = (p) => JSON.parse(fs.readFileSync(p, "utf8"));

// --- inventário por referências (HTML, imports, fetch literais, weeks) ---
const inventory = new Set(["/", "/index.html"]);
const addRef = (ref) => {
  if (!ref || ref.startsWith("#") || ref.startsWith("data:") || /^(https?:)?\/\//.test(ref)) return;
  const clean = ref.split(/[?#]/)[0];
  if (clean) inventory.add(clean.startsWith("/") ? clean : "/" + clean);
};

const html = fs.readFileSync("index.html", "utf8");
// Externa só é falha quando carrega recurso (src/link de asset). Âncora <a>
// (clique do usuário, ex.: assinatura FSS Labs) e <link rel="canonical"> são
// metadados/navegação, não carregam nada nem enviam dado do navegador.
for (const m of html.matchAll(/<([a-z]+)([^>]*)>/gi)) {
  const hm = m[2].match(/(?:href|src)="([^"]+)"/);
  if (!hm) continue;
  addRef(hm[1]);
  const tag = m[1].toLowerCase();
  const isAnchor = tag === "a";
  const isCanonical = tag === "link" && /rel="canonical"/.test(m[2]);
  if (/^(https?:)?\/\//.test(hm[1]) && !isAnchor && !isCanonical) {
    failures.push(`index.html: referência externa ${hm[1]}`);
  }
}

// --- ratchets do DNA FSS Labs ---
// tokens.css é cópia íntegra do canônico (skill fss-brand v1.0.0): hash fixo.
const TOKENS_SHA256 = "49adf1ba9fc9c1b071993bbf6046a181eb3fa8f1b9f0ed2e56f7c373e040232f";
const tokensPath = "assets/css/tokens.css";
if (!fs.existsSync(tokensPath)) {
  failures.push("assets/css/tokens.css ausente");
} else {
  const hash = crypto.createHash("sha256").update(fs.readFileSync(tokensPath)).digest("hex");
  check(hash === TOKENS_SHA256, `assets/css/tokens.css: sha256 ${hash} != canônico FSS ${TOKENS_SHA256} (drift de cópia)`);
}
// Sem pill 99px e sem emoji funcional (✅/❌/☕) em HTML/CSS/JS da superfície.
const scanFiles = ["index.html",
  ...fs.readdirSync("assets/css").filter((x) => x.endsWith(".css")).map((x) => `assets/css/${x}`),
  ...fs.readdirSync("assets/js").filter((x) => x.endsWith(".js")).map((x) => `assets/js/${x}`)];
for (const f of scanFiles) {
  const src = fs.readFileSync(f, "utf8");
  check(!/border-radius:\s*99px/.test(src), `${f}: border-radius 99px (pill) proibido pelo DNA FSS`);
  check(!/[✅❌☕]/.test(src), `${f}: emoji funcional (✅/❌/☕) proibido; use indicador limpo/texto`);
}
for (const ref of inventory) {
  if (ref !== "/") check(fs.existsSync("." + ref), `referência do index.html ausente no disco: ${ref}`);
}

const walkJs = (dir) => fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
  e.isDirectory() ? walkJs(path.join(dir, e.name))
    : e.isFile() && e.name.endsWith(".js") ? [path.join(dir, e.name)] : []);
const jsFiles = walkJs("assets/js").sort();
for (const file of jsFiles) {
  const src = fs.readFileSync(file, "utf8");
  check(!/https?:\/\//.test(src), `${file}: URL externa http(s) (rede só same-origin + sprites)`);
  for (const m of src.matchAll(/import\s+(?:[^"']*?\s+from\s+)?["'](\.[^"']+)["']/g)) {
    const target = path.normalize(path.join(path.dirname(file), m[1]));
    check(fs.existsSync(target), `${file}: import ausente ${m[1]} -> ${target}`);
    addRef(target);
  }
  for (const m of src.matchAll(/fetch\(\s*(["'])([^"']+)\1/g)) {
    check(m[2].startsWith("data/"), `${file}: fetch fora de data/: ${m[2]}`);
    check(fs.existsSync(m[2]), `${file}: fetch para arquivo ausente: ${m[2]}`);
    addRef(m[2]);
  }
}

// --- semanas: arquivo data/ existe e cabeçalho exato ---
const weeks = readJson("data/weeks.json");
check(Array.isArray(weeks) && weeks.length > 0, "data/weeks.json: lista vazia ou inválida");
for (const w of Array.isArray(weeks) ? weeks : []) {
  check(typeof w.file === "string" && w.file.startsWith("data/"), `weeks.json: file sem prefixo data/: ${w.file}`);
  if (typeof w.file !== "string") continue;
  check(fs.existsSync(w.file), `weeks.json: CSV ausente: ${w.file}`);
  addRef(w.file);
  if (fs.existsSync(w.file)) {
    const first = fs.readFileSync(w.file, "utf8").split(/\r?\n/)[0];
    check(first === "lvl,nome,daily,contrib,entrou", `${w.file}: cabeçalho inesperado: ${first}`);
  }
}

// Todo JSON em data/ precisa parsear (schema específico só no catálogo abaixo).
for (const f of fs.readdirSync("data").filter((x) => x.endsWith(".json")).sort()) {
  try { readJson(`data/${f}`); } catch (e) { failures.push(`data/${f}: JSON inválido: ${e.message}`); }
}

// --- catálogo de medalhas ---
// Invariantes reconstruídas de AGENTS.md/README (o repo não tinha script de
// aceites prévio): 20 buffs, 151 medalhas (dex 1-151) e as 5 lendárias sem
// penalidade. Mudança proposital do catálogo exige atualizar estas regras.
const catalog = readJson("data/pka_medals_catalog.json");
const buffs = Array.isArray(catalog.buffs) ? catalog.buffs : [];
check(buffs.length === 20, `catálogo: esperados 20 buffs, vieram ${buffs.length}`);
const buffIds = new Set();
for (const b of buffs) {
  check(typeof b.id === "string" && b.id !== "" && !buffIds.has(b.id), `catálogo: buff id vazio/duplicado: ${b.id}`);
  buffIds.add(b.id);
  check(typeof b.label === "string" && b.label !== "", `catálogo: buff ${b.id} sem label`);
  check(typeof b.category === "string" && b.category !== "", `catálogo: buff ${b.id} sem category`);
}
const medals = Array.isArray(catalog.medals) ? catalog.medals : [];
check(medals.length === 151, `catálogo: esperadas 151 medalhas, vieram ${medals.length}`);
const dexes = medals.map((m) => m.dex).sort((a, b) => a - b);
check(dexes.every((d, i) => d === i + 1), "catálogo: dex não é exatamente o conjunto 1-151");
const legendaryDex = [];
for (const md of medals) {
  check(typeof md.name === "string" && md.name !== "", `catálogo: medalha #${md.dex} sem nome`);
  check(buffIds.has(md.bonus), `catálogo: #${md.dex} bonus inválido: ${md.bonus}`);
  let spriteOk = false;
  try {
    const u = new URL(md.sprite);
    spriteOk = u.protocol === "https:" && u.hostname === "play.pokemonshowdown.com" && u.pathname.endsWith(".png");
  } catch { spriteOk = false; }
  check(spriteOk, `catálogo: #${md.dex} sprite fora de play.pokemonshowdown.com: ${md.sprite}`);
  check(md.penaltyBonus == null || buffIds.has(md.penaltyBonus),
    `catálogo: #${md.dex} penaltyBonus inválido: ${md.penaltyBonus}`);
  check(typeof md.penalty === "string" && md.penalty !== "", `catálogo: #${md.dex} sem penalty textual`);
  if (md.penalty === "Nenhuma") {
    legendaryDex.push(md.dex);
    check(md.penaltyBonus == null, `catálogo: lendária #${md.dex} com penaltyBonus preenchido`);
  }
}
legendaryDex.sort((a, b) => a - b);
check(JSON.stringify(legendaryDex) === JSON.stringify([144, 145, 146, 150, 151]),
  `catálogo: lendárias sem penalidade deveriam ser [144,145,146,150,151], vieram [${legendaryDex}]`);

// --- parser real de medalParse (extraído de medals.js, não cópia) ---
const medalsSrc = fs.readFileSync("assets/js/medals.js", "utf8");
const pStart = medalsSrc.indexOf("function medalParse(text) {");
const pEnd = medalsSrc.indexOf("\n  function medalApply()", pStart);
check(pStart >= 0 && pEnd > pStart, "medals.js: medalParse não encontrada para o aceite (assinatura mudou?)");
if (pStart >= 0 && pEnd > pStart) {
  const medalParse = new Function(`${medalsSrc.slice(pStart, pEnd)}\nreturn medalParse;`)();
  const sample = [
    "Você recebeu uma medalha (Dex #20)!",
    "outra linha Dex #20 qualquer",
    "Dex #1",
    "dex#151",
    "Dex #0",
    "Dex #152",
    "linha sem medalha",
  ].join("\n");
  const r = medalParse(sample);
  check(r.valid === 4 && r.invalid === 2, `medalParse: esperado valid=4 invalid=2, veio ${JSON.stringify(r)}`);
  check(r.counts[20] === 2 && r.counts[1] === 1 && r.counts[151] === 1,
    `medalParse: duplicadas/limites errados: ${JSON.stringify(r.counts)}`);
  const empty = medalParse("");
  check(empty.valid === 0 && empty.invalid === 0 && Object.keys(empty.counts).length === 0,
    `medalParse: log vazio deveria zerar, veio ${JSON.stringify(empty)}`);
}

fs.writeFileSync(process.env.CHECK_INVENTORY, [...inventory].join("\n") + "\n");

if (failures.length > 0) {
  for (const f of failures) console.error(`FAIL: ${f}`);
  process.exit(1);
}
console.log(`ok aceites: ${medals.length} medalhas, ${buffs.length} buffs, parser, semanas, rede same-origin+sprites`);
NODE

echo "== 3/3 servidor HTTP temporário: status 200 + content-type =="
# Prontidão por evento: lê a linha "Serving HTTP on ... port N" do coproc.
# O timeout do read é só teto anti-hang (orçamento), nunca assert de tempo.
coproc python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$ROOT" 2>&1
SERVER_PID="$COPROC_PID"
PORT=""
line=""
while IFS= read -r -t 10 -u "${COPROC[0]}" line; do
  if [[ "$line" =~ port[[:space:]]([0-9]+) ]]; then
    PORT="${BASH_REMATCH[1]}"
    break
  fi
done
[ -n "$PORT" ] || fail "servidor HTTP não anunciou a porta (morreu ao subir ou estourou o teto de 10s)"

check_http() {
  local url_path="$1"; shift
  local headers status ctype accepted="" a hline first_line
  headers="$(curl --noproxy '*' --connect-timeout 5 --max-time 10 -sS -D - -o /dev/null "http://127.0.0.1:${PORT}${url_path}")" \
    || fail "curl falhou: $url_path"
  # Parsing em bash puro: nada de `... | head` sob pipefail (SIGPIPE/141).
  first_line="${headers%%$'\n'*}"
  status="${first_line#* }"
  status="${status%% *}"
  [ "$status" = "200" ] || fail "HTTP $status (esperado 200): $url_path"
  ctype=""
  while IFS= read -r hline; do
    hline="${hline%$'\r'}"
    case "${hline,,}" in
      content-type:*)
        ctype="${hline#*:}"
        ctype="${ctype#"${ctype%%[![:space:]]*}"}"
        break
        ;;
    esac
  done <<<"$headers"
  ctype="${ctype,,}"
  for a in "$@"; do
    case "$ctype" in *"$a"*) accepted=1 ;; esac
  done
  [ -n "$accepted" ] || fail "content-type '$ctype' inesperado (esperado: $*) em $url_path"
  echo "ok http: $url_path [$ctype]"
}

expected_for() {
  case "$1" in
    *.html|/) echo "text/html" ;;
    *.css) echo "text/css" ;;
    *.js) echo "text/javascript application/javascript" ;;
    *.json) echo "application/json" ;;
    *.csv) echo "text/csv" ;;
    *.png) echo "image/png" ;;
    *.ico) echo "image/" ;;
    *.woff2) echo "font/woff2" ;;
    *.txt) echo "text/plain" ;;
    *.md) echo "text/markdown text/plain" ;;
    *) echo "" ;;
  esac
}

declare -A SEEN=()
check_path() {
  local p="$1"
  case "$p" in /*) ;; *) p="/$p" ;; esac
  [ -n "${SEEN[$p]:-}" ] && return 0
  SEEN[$p]=1
  # shellcheck disable=SC2046
  check_http "$p" $(expected_for "$p")
}

check_path "/"
while IFS= read -r p; do
  [ -n "$p" ] && check_path "$p"
done < "$INVENTORY"
# Complemento: tudo que está no disco em assets/ também responde.
for f in "${js_files[@]}"; do check_path "/$f"; done
shopt -s nullglob
for f in assets/css/*.css; do check_path "/$f"; done
for f in assets/fonts/*.woff2; do check_path "/$f"; done

echo "OK: todos os gates passaram"
