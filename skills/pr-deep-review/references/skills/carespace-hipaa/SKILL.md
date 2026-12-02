---
name: carespace-hipaa
description: |
  HIPAA / PHI safety em código Carespace. Use quando revisar qualquer coisa
  que toque dados clínicos — patient data, clinical decision support, treatment
  plans, clinical reports, audit logs, de-identification.

  Cobre backend (audit log, encryption at rest, BAA com vendors) e frontend
  (PHI em client-side storage, masking, secure display). BLOCKER em qualquer
  vazamento potencial de PHI.

  Trigger: revisão em código clínico (CDS, relatórios, tratamento), rotas que
  servem patient data, qualquer endpoint que toca MRN/SSN/CPF/datas, geração
  de PDFs com patient info, integração com PubMed/ClinicalTrials API.

  Cobre regulação: HIPAA (US) + LGPD (BR) + GDPR (EU) — todas têm requisitos
  similares para dados de saúde identificáveis.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: both
  domain: healthcare
  workspace: carespace
  scope: per-workspace
  activation: "Rodar `./setup.sh --here` em /Volumes/External/work/carespace/ — skill só fica disponível dentro do workspace Carespace, não em outros."
---

# HIPAA / PHI Safety — CareSpace

Code review focado em evitar vazamento de PHI (Protected Health Information). CareSpace lida com clinical data — qualquer falha aqui é **bloqueante regulatório**, não só técnico.

## Os 18 identificadores HIPAA (Safe Harbor)

Qualquer um destes torna dados individuais em PHI:

| # | Identificador | Exemplo CareSpace |
|---|---|---|
| 1 | Nomes | `patient.name`, `name: "João Silva"` em log |
| 2 | Geo < estado | cidade, CEP, bairro |
| 3 | Datas (não ano) | birthdate, admission, discharge, death |
| 4 | Telefone | `+55 11 99999-9999` |
| 5 | Fax | raro hoje |
| 6 | Email | `patient@email.com` |
| 7 | SSN / NIF / CPF | `123.456.789-00` |
| 8 | MRN | número de prontuário |
| 9 | Health plan ID | número do convênio |
| 10 | Account number | conta do paciente |
| 11 | Certificate/license | — |
| 12 | Vehicle ID | — |
| 13 | Device ID | serial de dispositivo médico |
| 14 | URL específica | `/patients/john-doe-123/records` |
| 15 | IP address | log de acesso |
| 16 | Biometric | impressão digital, retina, voz |
| 17 | Foto / imagem | foto do paciente |
| 18 | Other unique ID | qualquer outro identificador único |

**Regra:** se você consegue identificar um paciente único a partir dos dados, é PHI. Trate com BLOCKER.

## BLOCKER patterns (vazamento de PHI)

### 1. PHI em logs

```typescript
// ❌ BLOCKER
logger.info(`Patient ${patient.name} admitted`);
logger.debug(`MRN ${patient.mrn}: vitals = ${JSON.stringify(vitals)}`);
console.log(`Login: ${email}, MRN: ${mrn}`);  // ❌ double fail

// ✅ CORRETO
logger.info(`Patient ${patient.id} admitted`);  // só ID
logger.debug(`MRN [REDACTED]: vitals count = ${vitals.length}`);
```

**Severidade:** BLOCKER. Logs frequentemente vazam pra:
- Agregadores (Datadog, Sentry, Splunk)
- Backups sem criptografia
- Devs abrindo no Slack pra debug

### 2. PHI em URLs

```typescript
// ❌ BLOCKER
@Post('/patients/john-doe-123/records')
async getRecords(@Param('name') name: string) { ... }

// ✅
@Get('/patients/:patientId/records')   // ID opaco (UUID), não nome
async getRecords(@Param('patientId') id: string) { ... }
```

**Severidade:** BLOCKER. URLs ficam em:
- Logs de proxy/load balancer
- Referer headers
- Histórico do browser
- Share links

### 3. PHI em client-side storage

```typescript
// ❌ BLOCKER
localStorage.setItem('patient', JSON.stringify(patientData));
sessionStorage.setItem('mrn', patient.mrn);
document.cookie = `patient=${patient.id}`;

// ✅ Apenas ID opaco + sessão via cookie httpOnly+secure
sessionStorage.setItem('sessionId', opaqueSessionId);
```

**Severidade:** BLOCKER. Client-side storage é XSS-vulnerable e persistente.

### 4. PHI em mensagens de erro

```typescript
// ❌ BLOCKER
catch (e) {
  return res.status(500).json({
    error: e.message,
    stack: e.stack,
    patient: patient,  // ❌ leak total
  });
}

// ✅
catch (e) {
  logger.error('Patient lookup failed', { patientId: patient.id, error: e.message });
  return res.status(500).json({ error: 'Internal error', requestId: opaqueRequestId });
}
```

### 5. PHI em third-party sem BAA

```typescript
// ❌ BLOCKER
Sentry.captureException(e, { extra: { patient: patientData } });  // ❌ Sentry NÃO tem BAA
gtag('event', 'login', { email: patient.email });  // ❌ Google Analytics NÃO tem BAA

// ✅ Só ID opaco, ou vendor com BAA explícito
Sentry.captureException(e, { extra: { patientId: patient.id } });
gtag('event', 'login', { userId: patient.id });
```

**Regra:** antes de mandar PHI pra qualquer serviço externo, confirme BAA. Sem BAA → redacted ou ID-only.

### 6. Auth bypass em endpoint de PHI

```typescript
// ❌ BLOCKER
@Get('/patients/:id/summary')
async getSummary(@Param('id') id: string) {
  return this.patientService.getSummary(id);  // ❌ sem auth
}

// ✅ Auth + authorization
@Get('/patients/:id/summary')
@UseGuards(JwtAuthGuard, PatientAccessGuard)  // ← verifica que user pode ver este patient
async getSummary(@Req() req, @Param('id') id: string) {
  return this.patientService.getSummary(req.user, id);  // ← check de ownership
}
```

**Severidade:** BLOCKER. Auth bypass = breach notification obrigatória por HIPAA.

## MAJOR patterns

### 7. Missing audit log

**HIPAA §164.312(b) — Audit controls:** toda acesso a PHI precisa ser logado.

```typescript
// ❌ MAJOR (potencial BLOCKER em alguns contextos)
async getPatientSummary(patientId: string) {
  return this.prisma.patient.findUnique({ where: { id: patientId } });
  // ❌ sem audit trail
}

// ✅ Audit log
async getPatientSummary(userId: string, patientId: string) {
  const summary = await this.prisma.patient.findUnique({ where: { id: patientId } });
  
  await this.auditLog.create({
    data: {
      userId,           // quem acessou
      patientId,        // qual PHI
      action: 'READ',   // READ/UPDATE/DELETE/EXPORT
      resource: 'patient_summary',
      timestamp: new Date(),
      ipAddress: req.ip,
      userAgent: req.headers['user-agent'],
    },
  });
  
  return summary;
}
```

**Schema recomendado:**
```sql
CREATE TABLE phi_audit_log (
  id BIGSERIAL PRIMARY KEY,
  user_id UUID NOT NULL,
  patient_id UUID,
  action VARCHAR(20) NOT NULL,  -- READ, UPDATE, DELETE, EXPORT, PRINT
  resource VARCHAR(100) NOT NULL,
  resource_id VARCHAR(255),
  ip_address INET,
  user_agent TEXT,
  metadata JSONB,
  timestamp TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX idx_phi_audit_user ON phi_audit_log (user_id, timestamp);
CREATE INDEX idx_phi_audit_patient ON phi_audit_log (patient_id, timestamp);
```

**Mínimo:** quem, o quê, quando. **Ideal:** IP, user-agent, contexto.

### 8. Falta de encryption at rest

```typescript
// ❌ MAJOR
const config = {
  databaseUrl: 'postgres://user:pass@host/db',  // sem SSL
  backupPath: '/var/backups/patients.sql',  // ❌ plaintext
};

// ✅
// DB: Postgres com sslmode=require + column-level encryption pra SSN, MRN
// Backups: encrypted at rest (S3 SSE-KMS ou equivalent)
// Disks: encrypted via OS-level (LUKS, FileVault)
```

### 9. PHI em URL params (frontend)

```typescript
// ❌ MAJOR
const url = `/api/patients?email=${patient.email}&birthdate=${patient.birthdate}`;

// ✅ POST body, ou só ID opaco na URL
const url = `/api/patients/${patient.id}/summary`;
const body = await fetch(url, { method: 'POST', body: JSON.stringify({ filters }) });
```

### 10. Token claims com PHI

```typescript
// ❌ MAJOR
const token = jwt.sign({
  userId, name: patient.name, mrn: patient.mrn, birthdate: patient.birthdate,
}, secret);

// ✅ Tokens só com ID + role + permissions
const token = jwt.sign({
  sub: userId,           // subject
  roles: ['clinician'],
  scope: 'patient:read',
  iat: now,
  exp: now + 3600,
}, secret);
```

**Severidade:** MAJOR. Tokens vazam em logs, são cacheáveis em proxy/CDN, e ficam em muitos lugares.

### 11. Frontend: PHI em screenshots

```html
<!-- ❌ MAJOR em apps mobile -->
<PatientChartScreen>
  <Text>{patient.name}</Text>  <!-- captura de tela vaza -->
</PatientChartScreen>

<!-- ✅ Marcar telas com PHI como não-capturáveis -->
<PatientChartScreen android:screenCaptureDisabled="true">
  ...
</PatientChartScreen>
```

### 12. Auto-clear PHI em logout

```typescript
// ❌ MAJOR
// logout só limpa sessionStorage
function logout() {
  sessionStorage.clear();
}

// ✅ Clear ALL PHI state
function logout() {
  // Clear all client-side state
  queryClient.clear();  // React Query cache
  sessionStorage.clear();
  // Force reload to ensure no PHI in memory
  window.location.href = '/login';
}
```

## Backend-specific

### Encryption at rest

```typescript
// Sensitive fields precisam encryption column-level
const patientSchema = {
  id: 'uuid',
  // PHI fields — encrypted at rest
  ssn: 'encrypted:text',           // BAA-compliant KMS (AWS KMS, GCP KMS)
  mrn: 'encrypted:text',
  birthdate: 'encrypted:date',
  contactPhone: 'encrypted:text',
  contactEmail: 'encrypted:text',
};
```

**KMS (Key Management Service):**
- AWS KMS, GCP KMS, Azure Key Vault
- Rotation automática (90 dias)
- Audit log das chaves usadas (HIPAA também exige)

### Field-level encryption (Prisma + AWS KMS)

```typescript
// Prisma middleware pra encriptar antes de salvar
prisma.$use(async (params, next) => {
  if (params.model === 'Patient' && params.action === 'create') {
    if (params.args.data.ssn) {
      params.args.data.ssn = await encrypt(params.args.data.ssn);
    }
  }
  return next(params);
});
```

### De-identification antes de analytics

```typescript
// ❌ MAJOR: manda PHI pra analytics
analytics.track('Patient viewed', { mrn, birthdate, name });

// ✅ De-identify antes
const deidentified = {
  age: calculateAge(patient.birthdate),  // '34' em vez de '1990-05-12'
  gender: patient.gender,
  cohort: patient.cohort,                // OK se não identifica
  zip3: patient.zip?.substring(0, 3),   // 3 dígitos OK (HIPAA safe harbor)
};

analytics.track('Patient viewed', deidentified);
```

## Frontend-specific

### Masking de PHI em UI

```tsx
// ❌ MAJOR: PHI completo
<div>
  <span>{patient.mrn}</span>  {/* 12345678 */}
  <span>{patient.ssn}</span>  {/* 123-45-6789 */}
</div>

// ✅ Masked
<div>
  <span>MRN: ****{patient.mrn.slice(-4)}</span>  {/* ****5678 */}
  <span>SSN: ***-**-{patient.ssn.slice(-4)}</span>  {/* ***-**-6789 */}
</div>
```

**Mostre PHI completa só quando:** necessário pra tarefa ativa, com confirmação de "step-up auth".

### Print/Export restrictions

```typescript
// ❌ MAJOR: permite print de PHI sem audit
function exportPatientChart() {
  window.print();  // ❌ sem registro
}

// ✅ Audit + warning
async function exportPatientChart(patientId: string) {
  await auditLog.create({
    userId: currentUser.id,
    patientId,
    action: 'PRINT',
    resource: 'chart',
  });
  
  if (confirm('Charts contain PHI. Print only in secure environments. Continue?')) {
    window.print();
  }
}
```

## Test data — NUNCA use PHI real

```typescript
// ❌ BLOCKER
const testPatient = {
  name: 'João Silva',           // ❌ nome real
  cpf: '123.456.789-00',       // ❌ CPF real
  mrn: 'MRN12345',              // ❌ MRN real
  birthdate: '1990-05-12',
};

// ✅ Obviously fake
const testPatient = {
  name: 'Test Patient 001',
  cpf: '000.000.000-00',        // placeholder CPF
  mrn: 'TEST-MRN-001',
  birthdate: '1980-01-01',
};
```

**Regra:** dados de teste devem ser **visivelmente** falsos. Nunca copie registros reais pra teste.

## Carespace-specific concerns

### Clinical reports (PDF generation)

```typescript
// ❌ BLOCKER: PDF metadata vaza
const pdf = new PDFDocument({
  title: `Patient ${patient.name} Report`,  // ❌ PHI em metadata
  author: 'Dr. Smith',
  subject: `MRN ${patient.mrn}`,
});

// ✅ Strip metadata, use ID
const pdf = new PDFDocument({
  title: 'Clinical Report',
  author: 'Carespace',
  subject: `Report ID: ${report.id}`,
});

// E sempre encriptar PDF at rest + audit log
await this.auditLog.create({
  userId, patientId, action: 'EXPORT', resource: 'clinical_report', resourceId: report.id,
});
```

### Treatment plans (PDF com conteúdo clínico)

Mesmo princípio: usar ID no filename, PHI só dentro do conteúdo (que está encriptado), e audit log obrigatório.

### PubMed / ClinicalTrials API integration

```typescript
// ❌ MAJOR: query com PHI
const url = `https://api.pubmed.gov/search?term=${patient.condition}&patient=${patient.mrn}`;

// ✅ De-identify antes
const query = patient.condition;  // só o termo clínico, sem PHI
const url = `https://api.pubmed.gov/search?term=${encodeURIComponent(query)}`;

// E verificar BAA — PubMed é serviço público US gov (não tem BAA mas não tem PHI sendo enviado)
```

### AI / ML inference (carespace-poseestimation, carespace-3d-body)

```typescript
// ❌ BLOCKER: enviar PHI pra modelo externo
const response = await fetch('https://external-ml-api.example.com/infer', {
  body: JSON.stringify({ patientImage: patientPhoto, mrn: patient.mrn })
});

// ✅ De-identify + BAA com provider
const redacted = redactPatientPhoto(patientPhoto);  // remove metadata, strip identifying info
const response = await fetch('https://bcovered-ml.example.com/infer', {
  body: JSON.stringify({ image: redacted, studyId: opaqueStudyId })
});
```

## Cross-cutting

### Logging checklist

```typescript
// Helper pra logging seguro
function safeLog(message: string, context: Record<string, any>) {
  const redacted = redactPhi(context);  // remove campos PHI known
  logger.info(message, redacted);
}

// ❌ NUNCA log direto
logger.info('Patient admitted', patient);  // ❌ leak total
logger.info('Patient admitted', { name: patient.name });  // ❌ leak

// ✅
logger.info('Patient admitted', { patientId: patient.id, age: calculateAge(patient.birthdate) });
```

### Compliance workflow

Antes de deploy em produção, validar:

- [ ] BAA com todos vendors que tocam PHI
- [ ] Audit log habilitado e funcional
- [ ] Encryption at rest validada (DB + backups)
- [ ] TLS only (HSTS preload)
- [ ] Auth bypass tests rodaram
- [ ] De-identification tests passaram
- [ ] Logs revisados (nenhum PHI leak)
- [ ] Test data é obviously fake
- [ ] Third-party integrations têm BAA ou são de-identified

## Quando invocar esta skill

- Mudou endpoint que serve patient data
- Mudou geração de clinical report / treatment plan
- Adicionou nova integração externa (analytics, error tracking, ML, etc.)
- Mudou auth/authz em rotas de PHI
- Adicionou log novo
- Mudou schema de patient/clinical data
- Adicionou UI que mostra PHI (charts, summaries, etc.)
- Mudou política de retention / backup de PHI

## Caveats

- **HIPAA é US-only** — LGPD (BR), GDPR (EU), e regulações locais adicionam requisitos. CareSpace pode ter jurisdição misturada.
- **BAA tracking** não é responsabilidade de código — é processo/contract. Mas o código deve **assumir** que vendors sem BAA existem.
- **"De-identification"** é processo, não estado — re-identificação é possível cruzando datasets. Code review só verifica **o óbvio** (PHI explícito em logs/URLs).
- **Esta skill não substitui** security review dedicado, auditoria HIPAA formal, ou DPO/GDPR officer.
- **Skill `compliance-review` do time** (back-compliance-review, front-compliance-review) cobre pontos adicionais específicos do workflow CareSpace. Use em conjunto.
