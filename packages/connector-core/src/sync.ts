import type { RaesClient } from "./raes-client";
import type { InstitutionalSnapshot } from "./source";
import { buildAcademicObservations } from "./academic-review";

export type DetectionSummary = {
  studentsObserved: number; credentialsObserved: number; proposalsCreated: number; observationsUnchanged: number;
  canonicalWrites: 0; credentialsSkipped: number; skippedCredentialCodes: string[];
};
export async function detect(snapshot: InstitutionalSnapshot, raes: RaesClient, detectionId: string, credentialCode: string | null = null): Promise<DetectionSummary> {
  // Build every observation before submitting any proposal. Credentials with
  // broken references (e.g. no enrollment) are skipped and reported by code.
  const skipped: string[] = [];
  const observations = buildAcademicObservations(snapshot, credentialCode, { skipInconsistent: true, skipped });
  const summary: DetectionSummary = { studentsObserved: observations.length, credentialsObserved: 0, proposalsCreated: 0, observationsUnchanged: 0, canonicalWrites: 0, credentialsSkipped: skipped.length, skippedCredentialCodes: skipped.sort() };
  for (const observation of observations) {
    const result = await raes.submitReview(detectionId, observation);
    summary.credentialsObserved += observation.credenciales.length;
    summary.proposalsCreated += result.observaciones.filter(v => v.nueva).length;
    summary.observationsUnchanged += result.observaciones.filter(v => !v.nueva).length;
  }
  return summary;
}
