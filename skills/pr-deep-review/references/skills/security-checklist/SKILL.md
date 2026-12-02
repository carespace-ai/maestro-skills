---
name: security-checklist
description: |
  Checklist de segurança aplicável a qualquer stack. Use em revisão quando o
  diff toca auth, input handling, secrets, dependencies, encryption, network.
  Cobre OWASP top 10, secrets em código, deps com CVE, injection patterns.

  Trigger: revisão de qualquer código que toque autenticação, validação de
  input, config de segurança, ou dependências. BLOCKER em secrets hardcoded.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: neutral
---

# Security Checklist

Checklist de segurança **agnóstico de stack**. Use em revisão de qualquer diff que toque:

- Autenticação / autorização
- Input validation / output encoding
- Secrets, credenciais, chaves
- Dependencies (package.json, requirements.txt, Cargo.toml, go.mod)
- Network calls, CORS, headers
- Database queries
- File system access
- Crypto

## BLOCKER patterns (data leak / RCE / auth bypass)

### 1. Secrets em código

```typescript
// ❌ BLOCKER
const API_KEY = "sk-prod-abc123def456";
const DB_PASS = "admin123";
const SECRET = process.env.SECRET || "fallback-secret";  // ❌ fallback hardcoded

// ✅
const API_KEY = process.env.API_KEY!;
if (!API_KEY) throw new Error("API_KEY not configured");
```

**Variáveis comuns pra varrer:**
- AWS keys (`AKIA...`, `ASIA...`)
- GitHub tokens (`ghp_`, `gho_`, `ghs_`, `ghr_`, `ghu_`)
- JWT secrets
- Database passwords
- Private keys (`-----BEGIN ... PRIVATE KEY-----`)
- API keys (Stripe `sk_live_`, Slack `xox[abp]-`, OpenAI `sk-`, Anthropic)
- OAuth client secrets

### 2. SQL Injection

```typescript
// ❌ BLOCKER
const user = await db.query(`SELECT * FROM users WHERE id = '${userId}'`);
//                                  ↑ string interpolation em SQL

// ✅ Parameterized query
const user = await db.query('SELECT * FROM users WHERE id = $1', [userId]);

// ❌ BLOCKER: ORM raw com string
const users = await User.findAll({
  where: { name: { [Op.like]: `%${search}%` } }  // ❌ se search tem '%' ou '_', é injection
});

// ✅ Escape user input
const escaped = escapeLikePattern(search);
const users = await User.findAll({
  where: { name: { [Op.like]: `%${escaped}%` } }
});
```

### 3. Hardcoded credentials em config

```typescript
// ❌ BLOCKER
const config = {
  dbUrl: "postgres://admin:password@prod-db.example.com/myapp",
  redisUrl: "redis://:hardcoded@cache.example.com:6379",
};

// ✅
const config = {
  dbUrl: process.env.DATABASE_URL!,
  redisUrl: process.env.REDIS_URL!,
};
```

### 4. Auth bypass

```typescript
// ❌ BLOCKER
@Delete('/users/:id')
async deleteUser(@Param('id') id: string) {
  return this.usersService.delete(id);  // ❌ sem check de permissão
}

// ✅ Authorization check explícito
@Delete('/users/:id')
@UseGuards(JwtAuthGuard, RolesGuard)
@Roles('admin')
async deleteUser(@Req() req, @Param('id') id: string) {
  // ... validação adicional ...
  return this.usersService.delete(req.user.id, id);
}
```

## MAJOR patterns

### 5. Missing input validation

```typescript
// ❌ MAJOR
@Post('/users')
async create(@Body() data: any) {  // ❌ sem schema
  return this.usersService.create(data);
}

// ✅ Com schema/validator
@Post('/users')
async create(@Body() data: CreateUserDto) {  // class-validator/Zod/Pydantic
  return this.usersService.create(data);
}
```

### 6. XSS (frontend)

```tsx
// ❌ MAJOR
<div dangerouslySetInnerHTML={{ __html: userInput }} />

// ✅ Sem dangerouslySetInnerHTML; React escapa por default
<div>{userInput}</div>

// Se precisar de HTML sanitizado:
import DOMPurify from 'dompurify';
<div dangerouslySetInnerHTML={{ __html: DOMPurify.sanitize(userInput) }} />
```

### 7. Missing CSRF protection (state-changing endpoints)

**Severidade condicional ao tipo de auth:**

| Auth type | CSRF relevante? | Severidade se ausente |
|---|---|---|
| **JWT via `Authorization: Bearer ...`** (stateless) | ❌ não se aplica | não reportar |
| **API key via header** | ❌ não se aplica | não reportar |
| **OAuth2 com Bearer token** | ❌ não se aplica | não reportar |
| **Session cookie (web app tradicional)** | ✅ obrigatório | **MAJOR** |
| **Cookie httpOnly + SameSite=Strict** | ⚠️ mitigado (não precisa CSRF extra) | MINOR |
| **OAuth redirect flow (state param)** | ✅ obrigatório | **MAJOR** |

```typescript
// ❌ MAJOR — só em app web com session cookie
@Post('/api/transfer')
async transfer(@Body() data: TransferDto, @Req() req) {
  // sem CSRF token — cookie é auto-enviado pelo browser
  // attacker pode forçar request via XSS ou CSRF em outro site
}

// ✅ CSRF middleware (só se app usa cookies)
@Post('/api/transfer')
@UseGuards(CsrfGuard)
async transfer(@Body() data: TransferDto, @Req() req) { ... }
```

**Regra heurística:** se o endpoint valida via `Authorization: Bearer`, `X-API-Key`, ou similar em header — não levantar CSRF. Se valida via cookie de sessão — levantar como MAJOR.

### 8. Insecure random

```typescript
// ❌ MAJOR pra crypto, OK pra UI
const token = Math.random().toString(36);  // ❌ previsível

// ✅ Pra tokens, sessions, IDs
import { randomBytes } from 'crypto';
const token = randomBytes(32).toString('hex');
```

### 9. Path traversal

```python
# ❌ MAJOR
@app.get("/files")
async def get_file(path: str):
    return FileResponse(f"/var/data/{path}")  # ❌ ../../etc/passwd

# ✅ Validação contra whitelist
import os
ALLOWED = "/var/data/"
@app.get("/files")
async def get_file(path: str):
    full_path = os.path.normpath(os.path.join(ALLOWED, path))
    if not full_path.startswith(ALLOWED):
        raise HTTPException(403)
    return FileResponse(full_path)
```

### 10. Verbose error em produção

```typescript
// ❌ MAJOR em prod
catch (e) {
  return res.status(500).json({ error: e.message, stack: e.stack });  // leak de info
}

// ✅
catch (e) {
  logger.error(e);
  return res.status(500).json({ error: "Internal error" });
}
```

### 11. Logging de PII / secrets

```typescript
// ❌ MAJOR (compliance: GDPR/HIPAA/PCI)
logger.info(`Login: user=${email}, password=${password}`);  // ❌

// ✅
logger.info(`Login: user=${email}`);  // nunca log de senha, token, CPF, etc.
```

## Dependency audit

```bash
# Node
npm audit --audit-level=high
# ou
npx audit-ci

# Python
pip-audit
# ou
safety check

# Rust
cargo audit

# Go
go list -m -json all | nancy sleuth
```

**Severidade:** dependência com CVE HIGH/CRITICAL → **MAJOR** até atualizar.

## Headers HTTP (web)

```typescript
// ❌ MAJOR
app.use((req, res, next) => {
  // sem security headers
  next();
});

// ✅ Helmet.js (Node) ou equivalente
import helmet from 'helmet';
app.use(helmet());

// Headers esperados:
// Strict-Transport-Security: max-age=31536000
// Content-Security-Policy: default-src 'self'
// X-Frame-Options: DENY
// X-Content-Type-Options: nosniff
// Referrer-Policy: strict-origin-when-cross-origin
```

## CORS

```typescript
// ❌ MAJOR
app.use(cors({ origin: '*' }));  // permite qualquer origem

// ✅ Whitelist explícita
app.use(cors({
  origin: ['https://app.example.com', 'https://admin.example.com'],
  credentials: true,
}));
```

## Crypto

```typescript
// ❌ MAJOR
import crypto from 'crypto';
const hash = crypto.createHash('md5').update(password).digest('hex');  // ❌ MD5 é quebrado

// ✅ Pra password
import bcrypt from 'bcrypt';
const hash = await bcrypt.hash(password, 12);

// ✅ Pra HMAC/digital signature
crypto.createHmac('sha256', secret).update(data).digest('hex');
```

## Checklist de revisão (resumo)

| Item | Severidade se falhar |
|---|---|
| Secrets em código | **BLOCKER** |
| SQL injection | **BLOCKER** |
| Hardcoded credentials em config | **BLOCKER** |
| Auth bypass (endpoint sem guard) | **BLOCKER** |
| Input sem validação | MAJOR |
| XSS via dangerouslySetInnerHTML | MAJOR |
| CSRF protection ausente (state-changing) | MAJOR |
| Insecure random pra token | MAJOR |
| Path traversal | MAJOR |
| Verbose error em prod | MAJOR |
| PII/secret em log | MAJOR |
| CVE HIGH em dep | MAJOR |
| CORS `*` | MAJOR |
| MD5/SHA1 pra password | MAJOR |
| Security headers faltando | MAJOR |

## Quando invocar esta skill

- Diff toca `auth`, `login`, `session`, `token`, `password`
- Mudou config de DB, Redis, API externa
- Adicionou nova dep em package.json/requirements.txt
- Mudou CORS, helmet, CSP
- Novo endpoint que recebe input do user
- Mudou lógica de crypto

## Caveats

- **HIPAA compliance** (CareSpace) vai além dessa skill — tem PHI handling, audit logs, BAA agreements. Não coberto aqui.
- **Carespace-specific compliance** vive em skill separado (se/quando criar).
- Esta skill é **defense in depth** — não substitui security review dedicado.
