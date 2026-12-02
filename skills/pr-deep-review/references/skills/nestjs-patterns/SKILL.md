---
name: nestjs-patterns
description: |
  Padrões e antipadrões de NestJS. Use quando revisar código em projetos NestJS —
  verifica estrutura modular, DI, guards, interceptors, exception filters, DTOs
  com class-validator, type-safe controllers, pipes, async correctness.

  Trigger: revisão em carespace-admin, qualquer NestJS service, ou código com
  decorators @Module / @Controller / @Injectable.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: backend
---

# NestJS Patterns

Padrões idiomáticos e antipadrões comuns em NestJS. Use em revisão de código pra sinalizar violações de convention ou bugs latentes.

## Estrutura modular

| Camada | Responsabilidade | Antipadrão |
|---|---|---|
| Module | Agrupa controllers, services, providers de uma feature | Module gigante com tudo dentro |
| Controller | Roteamento HTTP, validação de input | Lógica de negócio no controller |
| Service | Regras de negócio, orquestração | Service chamando diretamente o DB |
| Repository/Entity | Acesso a dados | Service com queries inline |

```typescript
// ❌ ERRADO: lógica no controller
@Post()
async create(@Body() dto: CreateUserDto) {
  const exists = await this.userRepo.findOne({ where: { email: dto.email } });
  if (exists) throw new ConflictException();
  return this.userRepo.save(dto);  // ❌ regra de negócio aqui
}

// ✅ CORRETO: delega pro service
@Post()
async create(@Body() dto: CreateUserDto): Promise<User> {
  return this.usersService.create(dto);
}
```

## Dependency Injection

```typescript
// ✅ Sempre constructor injection, nunca service-locator
constructor(
  private readonly usersService: UsersService,
  private readonly logger: Logger,
) {}

// ❌ ERRADO: service-locator pattern
constructor(private readonly moduleRef: ModuleRef) {}
const svc = this.moduleRef.get(UsersService);  // esconde dependências
```

**Regra:** dependência explícita no construtor = testabilidade e visibilidade de acoplamento.

## Guards (autenticação/autorização)

```typescript
@UseGuards(JwtAuthGuard, RolesGuard)
@Roles('admin')
@Delete(':id')
async remove(@Param('id') string id) { ... }

// ❌ ERRADO: auth check inline
@Delete(':id')
async remove(@Param('id') string id, @Req() req) {
  if (req.user.role !== 'admin') throw new ForbiddenException();
  ...
}
```

## Interceptors

Use pra:
- Logging estruturado (request/response)
- Transform de output (ex: envelopar resposta)
- Timeout (com `timeout(ms)` do `rxjs`)
- Cache de resultado

```typescript
@UseInterceptors(ClassSerializerInterceptor)
```

## Exception filters

```typescript
@Catch(HttpException)
export class HttpExceptionFilter implements ExceptionFilter {
  catch(exception: HttpException, host: ArgumentsHost) {
    const ctx = host.switchToHttp();
    const response = ctx.getResponse<Response>();
    const status = exception.getStatus();
    response.status(status).json({
      statusCode: status,
      message: exception.message,
      timestamp: new Date().toISOString(),
    });
  }
}
```

**Regra:** exception filter GLOBAL (no `main.ts` ou `AppModule`) — não crie filtros por-controller.

## DTOs com class-validator

```typescript
// ✅ SEMPRE
export class CreateUserDto {
  @IsEmail()
  @IsNotEmpty()
  email: string;

  @IsString()
  @MinLength(8)
  password: string;

  @IsOptional()
  @IsEnum(Role)
  role?: Role;
}

// ❌ ERRADO: `@Body() data: any` — sem validação
```

**Bloqueante se:** controller recebe `@Body() data: any` ou similar sem DTO.

## Pipes

```typescript
@Param('id', ParseUUIDPipe) id: string     // valida formato UUID
@Body(ValidationPipe) dto: CreateUserDto   // valida DTO
```

## Async correctness

```typescript
// ❌ ERRADO: missing await
async getUser(id: string) {
  const user = this.userRepo.findOne({ where: { id } });  // ❌ promise não-awaitada
  return user;
}

// ✅ CORRETO
async getUser(id: string): Promise<User> {
  return this.userRepo.findOne({ where: { id } });
}

// ❌ ERRADO: Promise hell
async getUserWithRoles(id: string) {
  return this.userRepo.findOne({ where: { id } }).then(user => {
    return this.rolesRepo.findBy({ userId: user.id }).then(roles => ({ user, roles }));
  });
}

// ✅ CORRETO: await sequencial ou Promise.all
async getUserWithRoles(id: string) {
  const user = await this.userRepo.findOne({ where: { id } });
  const roles = await this.rolesRepo.findBy({ userId: user.id });
  return { user, roles };
}
```

## Antipadrões comuns (sinalize BLOCKER ou MAJOR)

| Antipadrão | Severidade |
|---|---|
| `@Body() data: any` sem DTO | **BLOCKER** (sem validação) |
| Lógica de negócio no controller | MAJOR |
| Service Locator (ModuleRef.get) | MAJOR |
| Missing await | **BLOCKER** se retorno é usado; senão MAJOR |
| `console.log` em produção | MINOR (use Logger) |
| `any` em service signature | MAJOR |
| Hardcoded secrets/config | **BLOCKER** |
| Ignorar exceptions (`catch {}`) | MAJOR |
| N+1 queries (loop com find) | MAJOR |
| Subscribe sem unsubscribe (RxJS) | MAJOR |

## Module Organization

```
src/
├── users/
│   ├── users.module.ts
│   ├── users.controller.ts
│   ├── users.service.ts
│   ├── dto/
│   │   └── create-user.dto.ts
│   ├── entities/
│   │   └── user.entity.ts
│   └── users.service.spec.ts
├── auth/
│   └── ... (mesma estrutura)
└── app.module.ts
```

**Regra:** uma feature = uma pasta = um module. Imports cruzados via `forwardRef` são code smell — reconsidere arquitetura.

## Testes

```typescript
// ✅ Unit test de service
describe('UsersService', () => {
  let service: UsersService;
  let repo: Repository<User>;
  
  beforeEach(async () => {
    const module = await Test.createTestingModule({
      providers: [
        UsersService,
        { provide: getRepositoryToken(User), useValue: mockRepo },
      ],
    }).compile();
    service = module.get(UsersService);
    repo = module.get(getRepositoryToken(User));
  });
  
  it('should create user', async () => {
    await service.create({ email: 'a@b.com', password: '12345678' });
    expect(repo.save).toHaveBeenCalled();
  });
});
```

**Regra:** service testado com mock do repository. Controller testado com `Test.createTestingModule` mockando o service.

## Quando invocar esta skill

- Mudou `@Controller`, `@Injectable`, `@Module`
- Mudou DTOs / validação
- Mudou guard / interceptor / exception filter
- Adicionou nova rota HTTP
- Refatorou module structure

## Caveats

- NestJS patterns podem diferir entre versões (v9 vs v10). Verifique `package.json` antes de aplicar.
- Não confundir com patterns de NestJS-native modules (cache, microservice, graphql) — esses têm patterns específicos adicionais.
