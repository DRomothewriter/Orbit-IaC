import {
  parseSarifReport,
  parseNpmAuditReport,
  parseZapXmlReport,
  classifyArtifactCategory,
  mapPipelineKey,
  resolveJobDependencies,
  computeFingerprint
} from '../src/parsers';

describe('Orbit Observability Parsers', () => {
  it('generates deterministic fingerprint hashes', () => {
    const h1 = computeFingerprint('Orbit-Backend', 'grype', 'CVE-2024-1234', 'package-lock.json', 'lodash');
    const h2 = computeFingerprint('Orbit-Backend', 'grype', 'CVE-2024-1234', 'package-lock.json', 'lodash');
    const h3 = computeFingerprint('Orbit-Frontend', 'grype', 'CVE-2024-1234', 'package-lock.json', 'lodash');
    expect(h1).toHaveLength(64);
    expect(h1).toBe(h2);
    expect(h1).not.toBe(h3);
  });

  it('parses SARIF v2.1.0 findings with severity, rule, file and line', () => {
    const sarif = {
      version: '2.1.0',
      runs: [
        {
          tool: {
            driver: {
              name: 'Trivy',
              rules: [
                {
                  id: 'AVD-AWS-0086',
                  shortDescription: { text: 'S3 bucket public access block missing' },
                  properties: { 'security-severity': '8.2' }
                }
              ]
            }
          },
          results: [
            {
              ruleId: 'AVD-AWS-0086',
              level: 'error',
              message: { text: 'Bucket does not have public access block' },
              locations: [
                {
                  physicalLocation: {
                    artifactLocation: { uri: 'media_storage.tf' },
                    region: { startLine: 15 }
                  }
                }
              ]
            }
          ]
        }
      ]
    };

    const findings = parseSarifReport(sarif, 'Orbit-IaC', 'trivy', 'IAC');
    expect(findings).toHaveLength(1);
    expect(findings[0]).toMatchObject({
      repo: 'Orbit-IaC',
      tool: 'trivy',
      sourceType: 'IAC',
      ruleId: 'AVD-AWS-0086',
      severity: 'HIGH',
      filePath: 'media_storage.tf',
      lineNumber: 15
    });
  });

  it('parses npm audit v2 JSON report and maps moderate to MEDIUM', () => {
    const auditJson = {
      auditReportVersion: 2,
      vulnerabilities: {
        express: {
          name: 'express',
          severity: 'high',
          via: [{ title: 'Open Redirect in express', url: 'https://github.com/advisories/GHSA-1234' }]
        },
        qs: {
          name: 'qs',
          severity: 'moderate',
          via: ['qs prototype pollution']
        }
      }
    };

    const findings = parseNpmAuditReport(auditJson, 'Orbit-Backend');
    expect(findings).toHaveLength(2);
    expect(findings.find((f) => f.packageName === 'express')?.severity).toBe('HIGH');
    expect(findings.find((f) => f.packageName === 'qs')?.severity).toBe('MEDIUM');
  });

  it('parses OWASP ZAP XML report alerts', () => {
    const zapXml = `<?xml version="1.0"?>
      <OWASPZAPReport>
        <site name="http://127.0.0.1:3000">
          <alerts>
            <alertitem>
              <pluginid>10021</pluginid>
              <alert>X-Content-Type-Options Header Missing</alert>
              <riskcode>2</riskcode>
              <uri>http://127.0.0.1:3000/health</uri>
            </alertitem>
          </alerts>
        </site>
      </OWASPZAPReport>`;

    const findings = parseZapXmlReport(zapXml, 'Orbit-Backend');
    expect(findings).toHaveLength(1);
    expect(findings[0]).toMatchObject({
      repo: 'Orbit-Backend',
      tool: 'owasp-zap',
      sourceType: 'DAST',
      ruleId: '10021',
      severity: 'MEDIUM',
      filePath: 'http://127.0.0.1:3000/health'
    });
  });

  it('classifies Orbit artifact categories accurately', () => {
    expect(classifyArtifactCategory('test-coverage-lcov')).toBe('coverage');
    expect(classifyArtifactCategory('sbom-and-grype-reports')).toBe('sbom');
    expect(classifyArtifactCategory('dast-owasp-zap-xml')).toBe('dast');
    expect(classifyArtifactCategory('release-supply-chain-bundle-v1.0.2')).toBe('release');
    expect(classifyArtifactCategory('terraform-drift-report')).toBe('drift');
    expect(classifyArtifactCategory('terraform-plan-preview')).toBe('plan');
    expect(classifyArtifactCategory('dev-secrets-reports')).toBe('secrets');
    expect(classifyArtifactCategory('sast-snyk-reports')).toBe('sarif');
  });

  it('maps pipeline keys and job DAG dependencies for Orbit workflows', () => {
    expect(mapPipelineKey('.github/workflows/ci-dev.yml', 'CI Dev Security & Build')).toBe('ci-dev');
    expect(mapPipelineKey('.github/workflows/security-main.yml', 'Security Main Gate')).toBe('security-main');
    expect(mapPipelineKey('.github/workflows/release.yml', 'Release, Supply Chain Security & Production Deploy')).toBe('release');
    expect(mapPipelineKey('.github/workflows/drift.yml', 'Terraform Drift Detection')).toBe('drift');

    expect(resolveJobDependencies('Orbit-Backend', 'security-main', 'DAST - OWASP ZAP API Scan')).toEqual([
      'container-sbom-grype'
    ]);
    expect(resolveJobDependencies('Orbit-IaC', 'security-main', 'Terraform Plan Preview (Read-Only)')).toEqual([
      'terraform-and-workflow-tests',
      'iac-compliance-checkov-trivy'
    ]);
  });
});
