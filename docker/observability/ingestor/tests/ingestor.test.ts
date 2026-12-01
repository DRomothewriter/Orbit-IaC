import crypto from 'crypto';
import { verifyGitHubSignature, syncVulnerabilitiesForTool } from '../src/ingestor-core';
import { NormalizedFinding } from '../src/parsers';

describe('Orbit Observability Ingestor Core', () => {
  it('verifies valid GitHub HMAC-SHA256 webhook signatures and rejects invalid ones', () => {
    const secret = 'super-secret-hmac';
    const payload = Buffer.from(JSON.stringify({ action: 'completed' }), 'utf8');
    const validSig = 'sha256=' + crypto.createHmac('sha256', secret).update(payload).digest('hex');

    expect(verifyGitHubSignature(payload, validSig, secret)).toBe(true);
    expect(verifyGitHubSignature(payload, 'sha256=deadbeef', secret)).toBe(false);
    expect(verifyGitHubSignature(payload, undefined, secret)).toBe(false);
  });

  it('inserts new OPEN vulnerabilities and marks missing ones as FIXED with PR traceability', async () => {
    const executedQueries: Array<{ text: string; params: unknown[] }> = [];
    const mockClient = {
      query: jest.fn(async (text: string, params: unknown[] = []) => {
        executedQueries.push({ text, params });
        if (text.includes('SELECT fingerprint_hash FROM vulnerabilities')) {
          return {
            rows: [{ fingerprint_hash: 'old-fixed-hash' }]
          };
        }
        return { rows: [] };
      })
    };

    const currentFindings: NormalizedFinding[] = [
      {
        fingerprintHash: 'new-open-hash',
        repo: 'Orbit-Backend',
        tool: 'grype',
        sourceType: 'CONTAINER',
        ruleId: 'CVE-2025-0001',
        cveId: 'CVE-2025-0001',
        packageName: 'openssl',
        filePath: 'Dockerfile',
        lineNumber: null,
        severity: 'HIGH',
        title: 'OpenSSL buffer issue'
      }
    ];

    const result = await syncVulnerabilitiesForTool(mockClient as any, {
      repo: 'Orbit-Backend',
      tool: 'grype',
      runId: 9001,
      detectedAt: new Date('2026-11-30T20:00:00Z'),
      canResolveOpenFindings: true,
      resolvedPrNumber: 42,
      resolvedPrUrl: 'https://github.com/DRomothewriter/Orbit-Backend/pull/42',
      findings: currentFindings
    });

    expect(result.upsertedCount).toBe(1);
    expect(result.resolvedCount).toBe(1);

    const resolveCall = executedQueries.find((q) => q.text.includes("status = 'FIXED'"));
    expect(resolveCall).toBeDefined();
    expect(resolveCall?.params).toContain(42);
    expect(resolveCall?.params).toContain('https://github.com/DRomothewriter/Orbit-Backend/pull/42');
    expect(resolveCall?.params).toContain('old-fixed-hash');
  });
});
