import crypto from 'crypto';

export type SeverityLevel = 'CRITICAL' | 'HIGH' | 'MEDIUM' | 'LOW' | 'INFO';
export type SourceType = 'SAST' | 'SCA' | 'DAST' | 'IAC' | 'CONTAINER' | 'SECRET';

export interface NormalizedFinding {
  fingerprintHash: string;
  repo: string;
  tool: string;
  sourceType: SourceType;
  ruleId: string;
  cveId: string | null;
  packageName: string | null;
  filePath: string | null;
  lineNumber: number | null;
  severity: SeverityLevel;
  title: string;
}

export function computeFingerprint(
  repo: string,
  tool: string,
  ruleOrCve: string,
  filePath: string | null,
  packageName: string | null
): string {
  const raw = [repo, tool, ruleOrCve, filePath ?? '', packageName ?? ''].join('::');
  return crypto.createHash('sha256').update(raw).digest('hex');
}

function mapSarifSeverity(level?: string, securitySeverity?: string | number): SeverityLevel {
  const score = securitySeverity !== undefined ? Number(securitySeverity) : Number.NaN;
  if (!Number.isNaN(score)) {
    if (score >= 9.0) return 'CRITICAL';
    if (score >= 7.0) return 'HIGH';
    if (score >= 4.0) return 'MEDIUM';
    return 'LOW';
  }
  switch ((level ?? '').toLowerCase()) {
    case 'error':
      return 'HIGH';
    case 'warning':
      return 'MEDIUM';
    case 'note':
      return 'LOW';
    default:
      return 'INFO';
  }
}

export function parseSarifReport(
  sarif: any,
  repo: string,
  tool: string,
  sourceType: SourceType
): NormalizedFinding[] {
  const findings: NormalizedFinding[] = [];
  const runs = Array.isArray(sarif?.runs) ? sarif.runs : [];

  for (const run of runs) {
    const rulesMap = new Map<string, any>();
    const rules = Array.isArray(run?.tool?.driver?.rules) ? run.tool.driver.rules : [];
    for (const r of rules) {
      if (r?.id) rulesMap.set(r.id, r);
    }

    const results = Array.isArray(run?.results) ? run.results : [];
    for (const res of results) {
      const ruleId = String(res?.ruleId ?? 'unknown-rule');
      const ruleMeta = rulesMap.get(ruleId);
      const secScore =
        res?.properties?.['security-severity'] ?? ruleMeta?.properties?.['security-severity'];
      const severity = mapSarifSeverity(res?.level, secScore);
      const loc = res?.locations?.[0]?.physicalLocation;
      const filePath: string | null = loc?.artifactLocation?.uri ?? null;
      const lineNumber: number | null =
        typeof loc?.region?.startLine === 'number' ? loc.region.startLine : null;
      const title =
        String(res?.message?.text ?? ruleMeta?.shortDescription?.text ?? ruleId).slice(0, 500);
      const cveMatch = ruleId.match(/CVE-\d{4}-\d+/i);
      const cveId = cveMatch ? cveMatch[0].toUpperCase() : null;

      findings.push({
        fingerprintHash: computeFingerprint(repo, tool, ruleId, filePath, null),
        repo,
        tool,
        sourceType,
        ruleId,
        cveId,
        packageName: null,
        filePath,
        lineNumber,
        severity,
        title
      });
    }
  }

  return findings;
}

function mapNpmSeverity(sev?: string): SeverityLevel {
  switch ((sev ?? '').toLowerCase()) {
    case 'critical':
      return 'CRITICAL';
    case 'high':
      return 'HIGH';
    case 'moderate':
      return 'MEDIUM';
    case 'low':
      return 'LOW';
    default:
      return 'INFO';
  }
}

export function parseNpmAuditReport(auditJson: any, repo: string): NormalizedFinding[] {
  const findings: NormalizedFinding[] = [];
  const vulns = auditJson?.vulnerabilities;
  if (!vulns || typeof vulns !== 'object') return findings;

  for (const [pkgName, entry] of Object.entries<any>(vulns)) {
    const severity = mapNpmSeverity(entry?.severity);
    const viaList = Array.isArray(entry?.via) ? entry.via : [];
    const firstAdvisory = viaList.find((v: any) => typeof v === 'object' && v !== null);
    const title = firstAdvisory?.title
      ? String(firstAdvisory.title)
      : typeof viaList[0] === 'string'
        ? viaList[0]
        : `Vulnerability in ${pkgName}`;
    const ghsaMatch = String(firstAdvisory?.url ?? '').match(/GHSA-[\w-]+/i);
    const ruleId = ghsaMatch ? ghsaMatch[0].toUpperCase() : `npm-${pkgName}`;

    findings.push({
      fingerprintHash: computeFingerprint(repo, 'npm-audit', ruleId, 'package-lock.json', pkgName),
      repo,
      tool: 'npm-audit',
      sourceType: 'SCA',
      ruleId,
      cveId: null,
      packageName: pkgName,
      filePath: 'package-lock.json',
      lineNumber: null,
      severity,
      title
    });
  }

  return findings;
}

export function parseZapXmlReport(xml: string, repo: string): NormalizedFinding[] {
  const findings: NormalizedFinding[] = [];
  const alertRegex = /<alertitem>([\s\S]*?)<\/alertitem>/gi;
  let match: RegExpExecArray | null;

  const extractTag = (block: string, tag: string): string | null => {
    const m = block.match(new RegExp(`<${tag}>([\\s\\S]*?)<\\/${tag}>`, 'i'));
    return m ? m[1].trim() : null;
  };

  while ((match = alertRegex.exec(xml)) !== null) {
    const block = match[1];
    const pluginId = extractTag(block, 'pluginid') ?? 'zap-unknown';
    const alertName = extractTag(block, 'alert') ?? extractTag(block, 'name') ?? pluginId;
    const riskCode = extractTag(block, 'riskcode') ?? '1';
    const uri = extractTag(block, 'uri');

    let severity: SeverityLevel = 'INFO';
    if (riskCode === '3') severity = 'HIGH';
    else if (riskCode === '2') severity = 'MEDIUM';
    else if (riskCode === '1') severity = 'LOW';

    findings.push({
      fingerprintHash: computeFingerprint(repo, 'owasp-zap', pluginId, uri, null),
      repo,
      tool: 'owasp-zap',
      sourceType: 'DAST',
      ruleId: pluginId,
      cveId: null,
      packageName: null,
      filePath: uri,
      lineNumber: null,
      severity,
      title: alertName
    });
  }

  return findings;
}

export function parseTrufflehogReport(jsonObj: any, repo: string): NormalizedFinding[] {
  if (!jsonObj || jsonObj.outcome !== 'failure') return [];
  const ruleId = 'trufflehog-verified-secret';
  return [
    {
      fingerprintHash: computeFingerprint(repo, 'trufflehog', ruleId, jsonObj.head ?? null, null),
      repo,
      tool: 'trufflehog',
      sourceType: 'SECRET',
      ruleId,
      cveId: null,
      packageName: null,
      filePath: jsonObj.head ?? null,
      lineNumber: null,
      severity: 'CRITICAL',
      title: `Verified secret detected in commit ${jsonObj.head ?? 'PR diff'}`
    }
  ];
}

export function classifyArtifactCategory(name: string): string {
  const lower = name.toLowerCase();
  if (lower.includes('coverage')) return 'coverage';
  if (lower.includes('sbom') || lower.includes('grype')) return 'sbom';
  if (lower.includes('zap') || lower.includes('dast')) return 'dast';
  if (lower.includes('release')) return 'release';
  if (lower.includes('drift')) return 'drift';
  if (lower.includes('plan')) return 'plan';
  if (lower.includes('secret')) return 'secrets';
  if (lower.includes('sarif') || lower.includes('snyk') || lower.includes('iac')) return 'sarif';
  return 'other';
}

export function mapPipelineKey(workflowPathOrName: string, workflowName = ''): string {
  const combined = `${workflowPathOrName} ${workflowName}`.toLowerCase();
  if (combined.includes('ci-dev') || combined.includes('ci dev')) return 'ci-dev';
  if (combined.includes('security-main') || combined.includes('security main')) return 'security-main';
  if (combined.includes('release')) return 'release';
  if (combined.includes('drift')) return 'drift';
  return 'other';
}

const JOB_DEPENDENCY_GRAPH: Record<string, Record<string, string[]>> = {
  'Orbit-Backend': {
    'SAST - SonarCloud Quality Gate': ['unit-tests'],
    'DAST - OWASP ZAP API Scan': ['container-sbom-grype'],
    'Deploy to EC2 Production (Manual Approval)': ['build-sign-attest']
  },
  'Orbit-Frontend': {
    'SAST - SonarCloud Quality Gate': ['unit-tests'],
    'DAST - OWASP ZAP Baseline Scan': ['sbom-grype'],
    'Deploy to S3 & CloudFront Production (Manual Approval)': ['build-sign-attest']
  },
  'Orbit-IaC': {
    'SAST - SonarCloud Quality Gate': ['terraform-and-workflow-tests'],
    'Terraform Plan Preview (Read-Only)': [
      'terraform-and-workflow-tests',
      'iac-compliance-checkov-trivy'
    ],
    'Apply Terraform to Production (Manual Approval)': ['build-sign-attest']
  }
};

export function resolveJobDependencies(repo: string, pipelineKey: string, jobName: string): string[] {
  if (pipelineKey === 'ci-dev' || pipelineKey === 'drift') return [];
  return JOB_DEPENDENCY_GRAPH[repo]?.[jobName] ?? [];
}
