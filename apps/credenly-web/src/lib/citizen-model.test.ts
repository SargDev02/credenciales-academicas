import assert from "node:assert/strict";
import test from "node:test";
import {
  isProfile,
  isVerification,
  isLink,
  isCredentials,
  onboardingStep,
  statusText,
  etiquetaCampoRevision,
  type Verification,
  type Profile,
  type RaesLink,
} from "./citizen-model";
const profile: Profile = {
  id: "fixture",
  nombres: "Prueba",
  apellidos: "Sintética",
  estado: "ACTIVO",
};
const verification: Verification = {
  id: "verification",
  tipoDocumento: "CC",
  numeroDocumento: "SYNTH-ONLY",
  nombres: "Prueba",
  apellidos: "Sintética",
  estado: "APROBADA",
  motivoFallo: null,
  motivoRevision: null,
  canLinkRaes: true,
};
const link: RaesLink = {
  id: "link",
  raesPersonaId: "person",
  verificacionIdentidadId: "verification",
  estado: "VERIFICADA",
};
test("onboarding advances from server profile/document/approval/link, never guessed identity", () => {
  assert.equal(onboardingStep(null, null, null), 1);
  assert.equal(onboardingStep(profile, null, null), 2);
  for (const estado of [
    "PENDIENTE",
    "PROCESADA",
    "REVISION",
    "RECHAZADA",
  ] as const)
    assert.equal(onboardingStep(profile, { ...verification, estado }, null), 3);
  assert.equal(onboardingStep(profile, verification, null), 4);
  assert.equal(onboardingStep(profile, verification, link), 5);
});
test("citizen model rejects unrecognized verification/link responses", () => {
  assert.equal(isProfile({ data: null }), true);
  assert.equal(isProfile({ data: profile }), true);
  assert.equal(isVerification({ data: verification }), true);
  assert.equal(
    isVerification({ data: { ...verification, estado: "AUTHENTIC_LEGAL" } }),
    false,
  );
  assert.equal(isLink({ data: link }), true);
  assert.equal(isLink({ data: { ...link, estado: "invented" } }), false);
});
test("academic responses must come from RAES without Credenly persistence", () => {
  assert.equal(
    isCredentials({ data: [], source: "RAES", persistedByCredenly: false }),
    true,
  );
  assert.equal(
    isCredentials({ data: [], source: "MOCK", persistedByCredenly: false }),
    false,
  );
  assert.equal(
    isCredentials({ data: [], source: "RAES", persistedByCredenly: true }),
    false,
  );
  assert.equal(
    isCredentials({
      data: [{ id: "malformed" }],
      source: "RAES",
      persistedByCredenly: false,
    }),
    false,
  );
});
const credential = {
  id: "credential",
  codigoRaes: "RAES-1",
  tipo: "DIPLOMA",
  categoria: "TÍTULO",
  estadoActual: "VIGENTE",
  versionActual: 1,
  revocadaAt: null,
  motivoRevocacion: null,
  anuladaAt: null,
  motivoAnulacion: null,
  institucion: null,
  programa: null,
  sede: null,
  version: null,
};
test("credential revision rejection is optional and validates its fields", () => {
  assert.equal(isCredentials({ data: [credential], source: "RAES", persistedByCredenly: false }), true);
  assert.equal(isCredentials({ data: [{ ...credential, revisionRechazada: null }], source: "RAES", persistedByCredenly: false }), true);
  const rejected = { motivo: "Dato no soportado", rechazadaAt: "2026-12-01T10:00:00Z", campos: ["estado"] };
  assert.equal(isCredentials({ data: [{ ...credential, revisionRechazada: rejected }], source: "RAES", persistedByCredenly: false }), true);
  for (const revisionRechazada of [
    { ...rejected, motivo: "" },
    { ...rejected, motivo: "x".repeat(1001) },
    { ...rejected, rechazadaAt: 2 },
    { ...rejected, campos: Array(51).fill("estado") },
    { ...rejected, campos: [1] },
  ]) {
    assert.equal(isCredentials({ data: [{ ...credential, revisionRechazada }], source: "RAES", persistedByCredenly: false }), false);
  }
});
test("revision field keys have readable Spanish labels", () => {
  for (const [key, label] of Object.entries({
    estado: "Estado",
    "contenido.titulo": "Título",
    "contenido.descripcion": "Descripción",
    "contenido.fechaEmision": "Fecha de emisión",
    "contenido.fechaGrado": "Fecha de grado",
    "contenido.numeroActa": "Acta",
    "contenido.numeroFolio": "Folio",
    "contenido.numeroLibro": "Libro",
    "programa.nombre": "Programa",
    "sede.nombre": "Sede",
    "relacion.programaSede": "Programa y sede",
    desconocida: "desconocida",
  })) assert.equal(etiquetaCampoRevision(key), label);
});
test("terminal academic and document states retain distinct labels", () => {
  assert.equal(statusText("REVOCADA"), "Revocada");
  assert.equal(statusText("ANULADA"), "Anulada");
  assert.equal(statusText("REVISION"), "En revisión");
});

test("calendar dates preserve their day while timestamps use the local timezone", async () => {
  const { date } = await import("./citizen-model");
  assert.equal(date("2026-10-18").includes("18"), true);
  assert.equal(date("2026-10-18T00:00:00Z").includes("17"), true);
  assert.equal(date(null), "No informada");
});
