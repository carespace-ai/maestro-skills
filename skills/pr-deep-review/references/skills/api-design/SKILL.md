---
name: api-design
description: |
  Code review de design de APIs HTTP (REST/RESTish + RPC). Cobre convenções
  REST (recursos plurais, verbos HTTP, status codes), versionamento, paginação
  (cursor vs offset), formato de erro (RFC 7807 Problem Details), rate limiting
  headers, idempotency keys em mutações, validação de input, cache headers,
  OpenAPI/Swagger sync, mass assignment, colisão de nome em contrato durável.

  Trigger: diff toca controllers NestJS, routes Express/Fastify, routers
  FastAPI, controllers Strapi, ou qualquer coisa com @Get/@Post/@Put/@Delete,
  @Controller, app.get/post/put/delete, @route.

  BLOCKER em: GET/HEAD com side-effect, mass assignment (PUT body inteiro sem
  DTO/schema), endpoint autenticado mas sem auth check, response expondo PHI
  sem sanitização.

  MINOR em: campo novo que repete um nome já publicado no mesmo contrato com
  outro sentido (ex.: `clientId` = tenant em 68 schemas (snapshot de 2026-10-29) do openapi.json da
  carespace-admin vs `clientId` = uuid do celular).

  Agnóstico de stack — funciona em NestJS, Express, Fastify, FastAPI, Django,
  Flask, Strapi, etc.
license: MIT
metadata:
  version: "0.2.0"
  author: fabiano
  stack: neutral
  domain: api
---

# API Design Review

Heurísticas de revisão pra design de APIs HTTP. Foco em **contrato** —
não implementação interna (outras skills cobrem: `nestjs-patterns`,
`python-fastapi`, `prisma-migrations`).

## Stack-agnostic (qualquer framework HTTP)

### BLOCKER

- **GET/HEAD com side-effect** — sempre usar POST/PUT/PATCH/DELETE pra mutação
  ```ts
  // ❌ BLOCKER
  @Get('users/:id/delete')
  deleteUser(@Param('id') id: string) { ... }

  // ✅
  @Delete('users/:id')
  removeUser(@Param('id') id: string) { ... }
  ```
  Justificativa: prefetch, web crawlers, browser back/forward cache, monitoring
  tools todos executam GET. Mutação em GET vaza dados e quebra retry semantics.

- **Mass assignment** — aceitar body inteiro sem filtro/DTO
  ```ts
  // ❌ BLOCKER — usuário pode mandar {role: 'admin', isVerified: true}
  @Post('users')
  create(@Body() body: any) { return this.users.create(body); }

  // ✅
  @Post('users')
  create(@Body() dto: CreateUserDto) { return this.users.create(dto); }
  ```
  Sempre usar DTO/schema de validação (class-validator, Zod, Pydantic, Marshmallow, etc).

- **Endpoint autenticado sem auth check** — bypass de guard/middleware
  ```ts
  // ❌ BLOCKER
  @Get('admin/users')
  listUsers() { return this.users.find(); }  // sem @UseGuards(AuthGuard)

  // ✅
  @UseGuards(AuthGuard, RolesGuard)
  @Roles('admin')
  @Get('admin/users')
  listUsers() { return this.users.find(); }
  ```

- **Response expondo PHI/PII sem sanitização** — senha hash vazando, tokens, etc.
  ```ts
  // ❌ BLOCKER
  return { id, email, passwordHash, ssn, ... };  // devolve tudo do model

  // ✅
  return { id, email };  // explicit pick fields
  ```
  Quando aplicável, complementar com `carespace-hipaa` (Carespace-specific).

- **Endpoint mutável sem auth** em superfície pública
  ```ts
  // ❌ BLOCKER — POST público sem rate limit + auth
  @Post('contact')
  @Public()  // allow unauthenticated
  submitContact(@Body() dto: ContactDto) { ... }  // sem captcha, sem rate limit
  ```
  Endpoints públicos mutáveis precisam de: rate limiting forte + captcha +
  CSRF (se session cookie) + audit log de tentativas.

### MAJOR

- **Inconsistent error format** — misturar formatos de erro
  ```jsonc
  // ❌ MAJOR — alguns endpoints retornam {error}, outros {message}, outros RFC 7807
  {"error": "not found"}
  {"message": "Invalid input"}
  {"type": "...", "title": "...", "status": 404}  // RFC 7807

  // ✅ padronizar em RFC 7807 (Problem Details for HTTP APIs)
  {
    "type": "https://api.example.com/errors/not-found",
    "title": "Resource not found",
    "status": 404,
    "detail": "User u_123 does not exist",
    "instance": "/users/u_123"
  }
  ```
  Strapi v5 já tem suporte parcial; NestJS precisa de interceptor customizado;
  FastAPI pode usar `fastapi-problem-details`.

- **Missing pagination em list endpoints** — unbounded list
  ```ts
  // ❌ MAJOR
  @Get('users')
  list() { return this.users.find(); }  // pode devolver 1M+ registros

  // ✅ cursor-based (preferred) ou offset-based
  @Get('users')
  list(@Query() page: PageQueryDto) { return this.users.find(page); }
  ```
  Regra: TODO endpoint de listagem (`GET /<resource>`) DEVE ter pagination.
  Decidir entre cursor vs offset:
  - **Cursor-based** (`?cursor=<opaque>&limit=50`): preferred pra feeds, lists
    que mudam frequentemente, infinite scroll. Estável durante inserções.
  - **Offset-based** (`?page=1&pageSize=20`): OK pra admin lists, relatórios
    estáticos, navegação por página. Inconsistente durante inserções.

- **Missing idempotency keys em mutações não-idempotentes**
  ```ts
  // ❌ MAJOR — POST de pagamento pode duplicar em retry
  @Post('payments')
  charge(@Body() dto: ChargeDto) { return this.payments.charge(dto); }

  // ✅
  @Post('payments')
  @Idempotent()  // custom decorator
  charge(@Headers('Idempotency-Key') key: string, @Body() dto: ChargeDto) {
    return this.payments.charge({ ...dto, idempotencyKey: key });
  }
  ```
  Obrigatório em: pagamentos, criação de PHI records, envio de email/SMS,
  qualquer ação com side-effect externo (Azure Service Bus publish, etc).

- **Missing rate limit headers** — cliente não sabe quanto pode chamar
  ```http
  ❌ MAJOR — só retorna 429 sem contexto
  HTTP/1.1 429 Too Many Requests

  ✅
  HTTP/1.1 429 Too Many Requests
  Retry-After: 60
  X-RateLimit-Limit: 100
  X-RateLimit-Remaining: 0
  X-RateLimit-Reset: 1640995200
  ```

- **Missing input validation em endpoint novo** — confiar no TS types
  ```ts
  // ❌ MAJOR — class-validator ausente
  @Post('users')
  create(@Body() body: any) { ... }
  // body pode ser {email: 123} (number), {email: null}, {email: '<script>'}

  // ✅
  class CreateUserDto {
    @IsEmail() @IsString() email: string;
    @IsString() @MinLength(8) password: string;
  }
  @Post('users')
  create(@Body() dto: CreateUserDto) { ... }
  ```
  Frameworks: NestJS `class-validator`, FastAPI `Pydantic`, Express `Zod`,
  Strapi `strapi-typed` ou validation custom.

- **Missing CORS config / overly permissive CORS**
  ```ts
  // ❌ MAJOR
  app.enableCors({ origin: '*' });  // qualquer site pode chamar

  // ✅
  app.enableCors({
    origin: ['https://app.example.com', 'https://admin.example.com'],
    credentials: true,
  });
  ```
  Carespace usa allowlist de origens (ver `config/middlewares.js`).

### MINOR

- **Inconsistent naming** — plural vs singular, kebab-case vs camelCase
  ```ts
  // ❌ MINOR
  @Get('user')           // singular
  @Get('user-profile')   // kebab
  @Get('userProfile')    // camel

  // ✅
  @Get('users')                       // plural resource
  @Get('users/:userId/profile')       // kebab pra path
  dto.userId: string                  // camel pra field name
  ```

- **Campo novo que colide com um nome já publicado no mesmo contrato** — mesmo
  nome, outro sentido. **MINOR.**
  ```ts
  // ❌ MINOR — `clientId` já é o tenant em 68 schemas (snapshot de 2026-10-29) do openapi.json
  // da carespace-admin (ActivityStream, BodyComposition, AdminGroupResponseDto…).
  // Aqui o mesmo nome é o uuid que o celular gera para idempotência.
  export class CreateMindfulnessPracticeDto {
    clientId: string;   // leitor vai entender como tenant
  }

  // ✅ — nome que diz de onde vem o id
  export class CreateMindfulnessPracticeDto {
    devicePracticeId: string;
  }
  ```
  **Escopo do vizinho:** o contrato inteiro, não só o DTO vizinho. Para campo
  de DTO/API, compare com **todos** os schemas do contrato OpenAPI
  (`openapi.json`), não só com os campos irmãos do mesmo DTO. Para coluna de
  DB, compare com o schema Prisma inteiro. Cite o vizinho com `arquivo:linha`
  (`openapi.json` conta).

  **Colisão ≠ prefixo ambíguo.** Colisão é o **mesmo nome** já publicado com
  outro sentido → **MINOR**. Reaproveitar um *prefixo* carregado sem repetir o
  nome inteiro (`clientPracticeId` carrega `client` = tenant, mas nenhum
  `clientPracticeId` existe no contrato) → ambiguidade → **NIT**.

  **Nome ditado pela issue não abre exceção.** Se a issue, o card ou o contrato
  de um consumidor já batiza o campo, o nome ainda entra na comparação: colisão
  no contrato é MINOR, e o `Fix direction` manda trocar o nome **na
  issue/contrato de origem junto**. "O issue pede assim" não suspende o check.

- **Missing API versioning** — quebrar contrato sem aviso
  ```ts
  // MINOR — sem versionamento
  @Controller('users')

  // ✅ — versionar URL ou header
  @Controller({ path: 'users', version: '1' })
  // ou header: Accept: application/vnd.api+json; version=1
  ```

- **Missing `Cache-Control` headers** em GET
  ```ts
  // MINOR
  @Get('users/:id')
  getUser() { ... }  // browser/cdn não sabe se pode cachear

  // ✅
  @Header('Cache-Control', 'private, max-age=60')
  @Get('users/:id')
  getUser() { ... }
  ```
  Regras:
  - `private, max-age=N` — cache no browser do usuário (dados por user)
  - `public, max-age=N` — cache em CDN (dados globais, sem PHI)
  - `no-store` — dados sensíveis (PHI, financeiro)
  - `no-cache` — sempre revalidar (Etag)

- **Missing ETag/Last-Modified** em GET
  ```ts
  // MINOR — cliente refaz GET inteiro a cada request
  @Get('users/:id')
  getUser() { ... }

  // ✅ — 304 Not Modified se versão não mudou
  @Get('users/:id')
  @Header('ETag', '...')  // hash do response
  getUser() { ... }
  ```

- **Missing OpenAPI/Swagger sync** — doc desatualizada
  ```ts
  // MINOR — adicionou endpoint mas esqueceu de documentar
  @Post('users/:id/avatar')
  uploadAvatar() { ... }
  // Swagger não lista /users/:id/avatar
  ```
  Carespace-strapi usa `@strapi/plugin-documentation` (regenera auto).
  NestJS usa `@nestjs/swagger` (precisa de decorators).
  FastAPI gera auto via Pydantic + type hints.

- **Pagination params sem bounds**
  ```ts
  // MINOR — pageSize pode ser 1M
  class PageQuery {
    page: number;
    pageSize: number;
  }

  // ✅
  class PageQuery {
    @IsInt() @Min(1) page: number = 1;
    @IsInt() @Min(1) @Max(100) pageSize: number = 20;
  }
  ```

- **Response envelope inconsistente**
  ```jsonc
  // ❌ MINOR — alguns endpoints wrap, outros não
  { "data": {...} }
  { ... }

  // ✅ padronizar (JSON:API spec ou custom)
  { "data": {...}, "meta": { "requestId": "..." } }
  ```

### NIT

- Comments em código de controller (lógica pertence a service)
- Hardcoded strings em mensagens de erro (deveria ser i18n key)
- `console.log` em vez de logger estruturado
- Status code errado (404 vs 422 vs 400 — confusão comum)
  - 400 Bad Request: malformed JSON
  - 422 Unprocessable Entity: validation failed (preferido pra input errors)
  - 404 Not Found: resource doesn't exist
- Falta `OPTIONS` handling (CORS preflight)

## Framework-specific additions

### NestJS

- Use `@HttpCode(204)` em DELETE que não retorna body
- Use `@Res({ passthrough: true })` se quiser set headers mas deixar framework serializar
- Interceptor global pra error format (RFC 7807)
- Pipe global `ValidationPipe({ transform: true, whitelist: true })` no main.ts

### FastAPI

- `response_model=UserResponse` pra garantir shape
- `status_code=201` em POST que cria
- Use `Depends()` pra auth, não decorator manual
- `HTTPException(status_code=422, detail=...)` — FastAPI converte auto

### Strapi v5

- Routes auto-geradas de `schema.json`; custom routes em `routes/<type>.js`
- Policies em `src/policies/`, registered no `schema.json`
- Use `sanitize.utils` pra omitir fields em response (`auth/sanitize-output`)
- Documentação auto via `@strapi/plugin-documentation`

### Express (sem framework)

- Use `express-validator` ou `zod-express-middleware`
- Mount error handler por último (4-arg middleware)
- Use `helmet` pra security headers
- Use `express-rate-limit` pra rate limiting

## Quando invocar esta skill

**Ativa quando o diff toca:**
- `*.controller.{ts,js}`, `*.router.{ts,js}`, `*.routes.{js,ts}`, `routes.js`
- `@Get`, `@Post`, `@Put`, `@Patch`, `@Delete`, `@Controller`, `@Route`
- `app.get`, `app.post`, `app.put`, `app.delete`, `router.`
- `@app.get`, `@app.post`, `@app.route` (FastAPI decorators)
- `strapi.documents()`, `strapi.entityService.*` em custom endpoints

**NÃO invoque quando:**
- Diff é puramente interno (services, lifecycles, helpers)
- Diff é só config de infraestrutura (Docker, CI, build)
- Diff é documentação (não tem código de API)

## Quando chamar outras skills junto

- **Auth/authz code:** invocar `security-checklist` também (CSRF, JWT, etc).
- **PHI handling:** invocar `carespace-hipaa` se WORKSPACE == carespace.
- **ORM queries em endpoint:** invocar `prisma-migrations` (NestJS) ou
  pattern equivalente (TypeORM, Drizzle, SQLAlchemy).
- **Schema migration que afeta API contract:** invocar skill de ORM migrations
  + abrir questão de versionamento.

## Quem NÃO chama esta skill

- Reviewer agent só invoca se diff toca controller/route code. Se diff é puramente
  interno (lifecycles, services), esta skill é pulada (mesmo se o repo tem API).
