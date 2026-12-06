import assert from "node:assert/strict";
import test from "node:test";
import { listCredentialsForPerson, ConsumerReadError } from "./consumer-read";
process.env.RAES_SUPABASE_URL = "https://consumer-read-fixture.supabase.co";
process.env.RAES_SUPABASE_SERVICE_ROLE_KEY = "fixture-server-key-never-public";
type FixtureRevision = { institucion_id: string; credencial_codigo_origen: string; estado: "APROBADA" | "RECHAZADA"; motivo_decision: string | null; revisada_at: string; cambios_detectados: Record<string, unknown> | null };
async function fixture(count: number, missingVersion: boolean, run: () => Promise<void>, revisions: FixtureRevision[] = []) {
  const original = globalThis.fetch;
  globalThis.fetch = async input => {
    const url = new URL(String(input));
    assert.equal(url.hostname, "consumer-read-fixture.supabase.co");
    const table = url.pathname.split("/").at(-1);
    if (table === "personas_maestra") return Response.json([{ id: "person" }]);
    if (table === "credenciales") {
      const offset = Number(url.searchParams.get("offset") ?? 0);
      return Response.json(Array.from({ length: Math.min(1000, count - offset) }, (_, i) => ({ id: `c${offset + i}`, institucion_id: "inst", codigo_origen: `code${offset + i}`, version_actual: 2 })), { headers: { "content-range": `${offset}-${Math.min(count - 1, offset + 999)}/${count}` } });
    }
    if (table === "credencial_versiones") {
      assert.ok(url.searchParams.get("or")?.includes("numero_version.eq.2"));
      const ids = url.searchParams.get("credencial_id")!.slice(4, -1).split(",");
      assert.ok(ids.length <= 50);
      return Response.json(missingVersion ? [] : ids.map(id => ({ credencial_id: id, numero_version: 2, titulo: "Current" })));
    }
    assert.equal(table, "solicitudes_revision_academica");
    const codes = url.searchParams.get("credencial_codigo_origen")!.slice(4, -1).split(",");
    assert.ok(codes.length <= 50);
    const selected = revisions.filter(r => codes.includes(r.credencial_codigo_origen));
    selected.sort((a, b) => url.searchParams.get("order")?.includes("revisada_at.asc")
      ? a.revisada_at.localeCompare(b.revisada_at)
      : b.revisada_at.localeCompare(a.revisada_at));
    return Response.json(selected);
  };
  try { await run(); } finally { globalThis.fetch = original; }
}
test("más de 1000 credenciales se devuelven con sus versiones vigentes", async () => fixture(1001, false, async () => {
  const result = await listCredentialsForPerson("person");
  assert.equal(result.length, 1001); assert.ok(result.every(c => c.currentVersion.numero_version === 2));
}));

const rejectedFields = { ...Object.fromEntries(Array.from({ length: 55 }, (_, i) => [`campo${String(i).padStart(2, "0")}`, true])), "contenido.titulo": true };
test("rechazo más reciente se expone con motivo íntegro y campos ordenados limitados a 50", async () => fixture(1, false, async () => {
  const result = await listCredentialsForPerson("person");
  assert.deepEqual(result[0]!.revisionRechazada, { motivo: "x".repeat(1000), rechazadaAt: "2026-02-01T00:00:00Z", campos: Object.keys(rejectedFields).sort().slice(0, 50) });
  assert.equal("institucion_id" in result[0]!, false); assert.equal("codigo_origen" in result[0]!, false);
}, [{ institucion_id: "inst", credencial_codigo_origen: "code0", estado: "RECHAZADA", motivo_decision: "x".repeat(1000), revisada_at: "2026-02-01T00:00:00Z", cambios_detectados: rejectedFields }]));

test("aprobación posterior y solicitudes pendientes no exponen rechazo", async () => {
  const approved: FixtureRevision[] = [
    { institucion_id: "inst", credencial_codigo_origen: "code0", estado: "APROBADA", motivo_decision: null, revisada_at: "2026-02-02T00:00:00Z", cambios_detectados: {} },
    { institucion_id: "inst", credencial_codigo_origen: "code0", estado: "RECHAZADA", motivo_decision: "No", revisada_at: "2026-02-01T00:00:00Z", cambios_detectados: {} },
  ];
  await fixture(1, false, async () => assert.equal((await listCredentialsForPerson("person"))[0]!.revisionRechazada, null), approved);
  await fixture(1, false, async () => assert.equal((await listCredentialsForPerson("person"))[0]!.revisionRechazada, null));
});

test("revision de igual código de otra institución no se mezcla", async () => fixture(1, false, async () => {
  assert.equal((await listCredentialsForPerson("person"))[0]!.revisionRechazada, null);
}, [{ institucion_id: "otra", credencial_codigo_origen: "code0", estado: "RECHAZADA", motivo_decision: "No aplica", revisada_at: "2026-02-01T00:00:00Z", cambios_detectados: { estado: true } }]));
test("una versión vigente ausente produce error íntegro en vez de respuesta parcial", async () => fixture(1, true, async () => {
  await assert.rejects(listCredentialsForPerson("person"), e => e instanceof ConsumerReadError && e.code === "CREDENTIAL_CURRENT_VERSION_MISSING");
}));

test("credential reads reject excessive result counts instead of looping indefinitely", async () => fixture(10001, false, async () => {
  await assert.rejects(listCredentialsForPerson("person"), e => e instanceof ConsumerReadError && e.status === 503 && e.code === "CREDENTIAL_LIST_UNSTABLE_OR_TOO_LARGE");
}));
