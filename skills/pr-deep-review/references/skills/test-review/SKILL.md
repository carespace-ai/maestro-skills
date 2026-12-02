---
name: test-review
description: |
  Code review de testes (unit, integration, e2e). Cobre qualidade de
  assertions, coverage de edge cases, test isolation, mocking hygiene,
  fixture safety (no PHI/secret em test data), naming, organization.
  Agnóstico de stack — funciona em Jest/Vitest/pytest/JUnit/Go test/
  Rust test.

  Trigger: revisão em arquivos de teste (`*.test.ts`, `*_test.py`,
  `*_spec.rb`, `Test*.java`, `*_test.go`, `*.spec.ts`, `*.spec.py`),
  ou diretórios `__tests__/`, `test/`, `spec/`, `e2e/`, `tests/`.

  Também aciona quando diff adiciona arquivo em `src/` sem teste
  correspondente (heurística de cobertura).

  BLOCKER em: teste vazio/sem assertions, mock que esconde bugs,
  fixture com PHI/secret real, test flaky conhecido, test que depende
  de ordem (test pollution).

  Complementary a `code-review` (workflow) e `security-checklist`
  (security-focused). Não duplica — foca em qualidade de test code.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: neutral
  domain: testing
---

# Test Review — Quality & Coverage

Heurísticas pra revisar **qualidade** de testes. Foco em **assertions
eficazes**, **isolation**, **mocking honesty**, **fixture safety**, e
**coverage de edge cases**. Não cobre workflow de CI nem security
(que estão em outras skills).

## BLOCKER patterns

### Test vazio / sem assertions

```ts
// ❌ BLOCKER
it('should create user', async () => {
  await service.create({ email: 'a@b.com' });
  // no assertion
});

// ❌ BLOCKER — assertion trivial
it('true is true', () => {
  expect(true).toBe(true);
});

// ✅
it('should create user', async () => {
  const result = await service.create({ email: 'a@b.com' });
  expect(result.id).toBeDefined();
  expect(result.email).toBe('a@b.com');
});
```

Test sem assert é pior que não ter test — dá **falsa confiança** de que
o código funciona quando ele pode estar quebrado.

### Mock que esconde bugs (também conhecido como "over-mocking")

```ts
// ❌ BLOCKER — mock de tudo, nada real é testado
it('should process payment', async () => {
  const mockDb = { save: jest.fn().mockResolvedValue({}) };
  const mockStripe = { charge: jest.fn().mockResolvedValue({ id: 'ch_1' }) };
  const mockEmail = { send: jest.fn().mockResolvedValue({}) };
  const service = new PaymentService(mockDb, mockStripe, mockEmail);

  await service.process({ amount: 100 });

  expect(mockStripe.charge).toHaveBeenCalledWith({ amount: 100 });
  // ^ só verifica que mock foi chamado, não que lógica é correta
});

// ✅ — mock só I/O boundary, lógica real testada
it('should calculate fee before charging', async () => {
  const realDb = new InMemoryDb();
  const mockStripe = { charge: jest.fn().mockResolvedValue({ id: 'ch_1' }) };
  const service = new PaymentService(realDb, mockStripe, noopEmail);

  await service.process({ amount: 100 });

  const record = await realDb.findOne({ id: result.id });
  expect(record.fee).toBe(2.50);  // fee calc é o que importa, test real
});
```

### Fixture com PHI/secret real

```ts
// ❌ BLOCKER (HIPAA §164.514)
const patient = {
  ssn: '123-45-6789',
  mrn: 'MRN123456',
  dob: '1980-01-01',
  firstName: 'John',
  lastName: 'Doe',
};

// ❌ BLOCKER
const apiKey = 'sk_live_abc123...';

// ✅
const patient = {
  ssn: 'XXX-XX-XXXX',         // sintaxe válida, valor fake
  mrn: `MRN-${faker.string.alphanumeric(8)}`,
  dob: faker.date.birthdate(),
  firstName: faker.person.firstName(),
  lastName: faker.person.lastName(),
};

// ✅ — factory/faker gera dados sintéticos válidos
```

**Regra Carespace:** qualquer fixture com campos `ssn`, `mrn`, `dob`,
`firstName`, `lastName`, `address`, `phone`, `email` real → BLOCKER.
Usar faker (`@faker-js/faker`, `factory_boy`, `Faker` Python lib, etc).

### Test flaky conhecido

```ts
// ❌ BLOCKER se marcado como flaky no test runner
// jest --testNamePattern='flaky:'
it('flaky: should retry on timeout', async () => { ... });

// ❌ BLOCKER — dependência de timing
it('should update after delay', async () => {
  service.start();
  await new Promise((r) => setTimeout(r, 100));
  expect(service.status).toBe('updated');
});

// ✅ — fake timers + assertion em evento
jest.useFakeTimers();
it('should update after delay', async () => {
  service.start();
  jest.advanceTimersByTime(100);
  expect(service.status).toBe('updated');
});
```

Se um test é flaky há >3 runs, **marcar como `@flaky` no nome** + abrir
issue. Se está marcado e não tem issue linkada = BLOCKER.

### Test pollution (depende de ordem)

```ts
// ❌ BLOCKER — test 2 depende de test 1
let counter = 0;
it('test 1', () => { counter = 5; });
it('test 2', () => { expect(counter).toBe(5); });  // falha se rodado sozinho

// ✅ — isolation via beforeEach
let counter: number;
beforeEach(() => { counter = 0; });
it('test 1', () => { counter = 5; expect(counter).toBe(5); });
it('test 2', () => { counter = 3; expect(counter).toBe(3); });
```

## MAJOR patterns

### Test que testa implementação, não comportamento

```ts
// ❌ MAJOR — verifica state interno
it('should set internal flag', () => {
  service.process(data);
  expect((service as any)._internalFlag).toBe(true);
});

// ✅ — verifica comportamento observável
it('should return processed result', () => {
  const result = service.process(data);
  expect(result.status).toBe('processed');
});
```

### Coverage só do happy path

```ts
// ❌ MAJOR — happy path só
describe('divide', () => {
  it('divides positive numbers', () => {
    expect(divide(10, 2)).toBe(5);
  });
});

// ✅ — edge cases incluídos
describe('divide', () => {
  it('divides positive numbers', () => {
    expect(divide(10, 2)).toBe(5);
  });
  it('throws on divide by zero', () => {
    expect(() => divide(10, 0)).toThrow(DivisionByZeroError);
  });
  it('handles negative numbers', () => {
    expect(divide(-10, 2)).toBe(-5);
  });
  it('handles zero numerator', () => {
    expect(divide(0, 5)).toBe(0);
  });
  it('returns decimal for non-integer results', () => {
    expect(divide(10, 3)).toBeCloseTo(3.333, 2);
  });
});
```

**Heurística:** método público sem test de error case = MAJOR.
Se método tem `throw` no source, deve ter test que valida throw.

### Assertions fracas

```ts
// ❌ MAJOR
expect(result).toBeTruthy();         // aceita qualquer truthy
expect(result).toBeDefined();        // não verifica valor
expect(items.length).toBeGreaterThan(0);  // não verifica conteúdo
expect(user.name).toContain('John');  // substring, não match exato

// ✅
expect(result).toEqual({ id: 'u_1', email: 'a@b.com' });
expect(items).toHaveLength(3);
expect(items).toEqual([{ id: 1 }, { id: 2 }, { id: 3 }]);
expect(user.name).toBe('John Doe');
```

### Mock que retorna undefined vazio

```ts
// ❌ MAJOR — mock sem retorno explícito = undefined
const mockDb = { findUser: jest.fn() };

// ✅ — sempre declarar retorno
const mockDb = { findUser: jest.fn().mockResolvedValue(null) };
// ou
const mockDb = { findUser: jest.fn().mockResolvedValue({ id: 'u_1', email: 'a@b.com' }) };
```

### Test naming mismatch

```ts
// ❌ MAJOR — nome promete uma coisa, código faz outra
it('should return user', () => {
  const result = service.findUser('u_1');
  expect(result).toBeNull();  // null !== user
});

// ✅ — alinhar nome ao comportamento real
it('should return null when user not found', () => {
  const result = service.findUser('nonexistent');
  expect(result).toBeNull();
});
```

### New files sem teste correspondente

**Heurística:** diff adiciona `src/foo.ts` mas não toca
`src/foo.test.ts`, `src/foo.spec.ts`, ou `__tests__/foo.test.ts`.
**MAJOR** se o arquivo exporta função pública / classe / endpoint.

```bash
# Auto-detect: listar arquivos novos em src/ e checar teste
gh pr diff --name-only | grep -E '^src/.*\.(ts|js|py)$' | while read f; do
  test_file="${f%.ts}.test.ts"
  spec_file="${f%.ts}.spec.ts"
  [ -f "$test_file" ] || [ -f "$spec_file" ] || echo "MISSING TEST: $f"
done
```

Exceções (não MAJOR):
- Arquivo de tipo puro (`types.ts`, `interfaces.ts`, `*.d.ts`)
- Constantes / config (`constants.ts`, `config.ts`)
- Index / barrel (`index.ts`)
- Migration / schema (`schema.prisma`, `migrations/*.sql`)

### Snapshot tests desatualizados

```ts
// ❌ MAJOR — commit inclui `--update-snapshot` sem justificativa
// PR title: "fix: update user snapshots"
// Body: nada sobre por que snapshot mudou
```

Se diff inclui mudança em `__snapshots__/*.snap` **E** o test logic
também mudou, pode ser legítimo. Se só snapshot mudou, é BLOCKER-worthy
(snapshot drift sem explanation).

### E2E tests com timing dependente

```ts
// ❌ MAJOR
await page.waitForTimeout(2000);  // magic number
await page.click('button');

// ✅ — esperar evento/selector
await page.locator('button:has-text("Submit")').waitFor({ state: 'visible' });
await page.click('button:has-text("Submit")');
```

### Test depende de network real

```ts
// ❌ MAJOR — fetch real
const response = await fetch('https://api.real.com/data');
expect(response.status).toBe(200);

// ✅ — MSW (Mock Service Worker) ou nock
import { http, HttpResponse } from 'msw';
import { setupServer } from 'msw/node';
const server = setupServer(http.get('https://api.real.com/data', () => HttpResponse.json({})));
beforeAll(() => server.listen());
afterEach(() => server.resetHandlers());
afterAll(() => server.close());

const response = await fetch('https://api.real.com/data');
expect(response.status).toBe(200);
```

## MINOR patterns

### Naming inconsistente

```ts
// ❌ MINOR — mistura styles
describe('UserService', () => {
  it('should create user', () => { ... });
  it('creates_the_user', () => { ... });   // snake_case no meio
  it('WHEN_user_THEN_validates', () => { ... });  // BDD style mistura
});

// ✅ — padrão consistente
describe('UserService', () => {
  it('should create user', () => { ... });
  it('should validate email format', () => { ... });
});
```

### Arrange/Act/Assert não separados

```ts
// ❌ MINOR
it('should create user', () => {
  const dto = { email: 'a@b.com', name: 'John' };
  const repo = new MockRepo();
  const service = new UserService(repo);
  const result = await service.create(dto);
  expect(result.id).toBeDefined();
  expect(result.email).toBe('a@b.com');
});

// ✅ — blank lines entre AAA
it('should create user', async () => {
  // Arrange
  const dto = { email: 'a@b.com', name: 'John' };
  const repo = new MockRepo();
  const service = new UserService(repo);

  // Act
  const result = await service.create(dto);

  // Assert
  expect(result.id).toBeDefined();
  expect(result.email).toBe('a@b.com');
});
```

### Magic numbers sem context

```ts
// ❌ MINOR
await new Promise((r) => setTimeout(r, 1500));
expect(result).toHaveLength(42);

// ✅
await new Promise((r) => setTimeout(r, DEBOUNCE_MS));  // 1500
expect(result).toHaveLength(MAX_USERS_PER_PAGE);     // 42
```

### Setup duplicado entre tests

```ts
// ❌ MINOR
it('test 1', () => {
  const repo = new MockRepo();
  const service = new UserService(repo);
  service.create({ email: 'a@b.com' });
});

it('test 2', () => {
  const repo = new MockRepo();
  const service = new UserService(repo);
  service.create({ email: 'b@c.com' });
});

// ✅ — beforeEach
let repo: MockRepo;
let service: UserService;
beforeEach(() => {
  repo = new MockRepo();
  service = new UserService(repo);
});

it('test 1', async () => {
  await service.create({ email: 'a@b.com' });
});

it('test 2', async () => {
  await service.create({ email: 'b@c.com' });
});
```

### Console.log left em test

```ts
// ❌ MINOR
it('should process', async () => {
  const result = await service.process(data);
  console.log('DEBUG result:', result);  // esqueceu de remover
  expect(result).toBeDefined();
});

// ✅ — remover ou usar logger estruturado
```

### Assertion count >1 sem comment

```ts
// ❌ MINOR — múltiplas assertions sem dizer o que cada uma valida
it('should create user', async () => {
  const result = await service.create(dto);
  expect(result.id).toBeDefined();
  expect(result.email).toBe('a@b.com');
  expect(result.createdAt).toBeInstanceOf(Date);
  expect(result.status).toBe('active');
  expect(result.role).toBe('user');
});

// ✅ — comment curto por assertion, ou refactor em helper
```

## NIT patterns

- Comments no test que descrevem o que tá testando (deveria estar no describe)
- `it` vs `test` misturado no mesmo arquivo
- Imports não ordenados (alfabético ou grupos: jest, lib, local)
- Empty test files (skipped via `it.skip` em tudo)
- Magic strings repetidas (`'a@b.com'` em 5 testes) — extrair `TEST_EMAIL` constant

## Framework-specific patterns

### Jest / Vitest

- `jest.fn()` vs `vi.fn()` — usar o do runner (Vitest: `vi`)
- `jest.useFakeTimers()` + `jest.advanceTimersByTime()` pra timing
- `jest.spyOn(obj, 'method')` vs `jest.mock('module')` — preferir spy pra partial
- `screen.getByRole()` (RTL) em vez de `getByTestId()` (acessibilidade first)

### pytest

- `conftest.py` pra fixtures compartilhadas
- `@pytest.mark.parametrize` pra data-driven tests
- `tmp_path` fixture pra filesystem (não polui cwd)
- `monkeypatch.setattr()` pra mock (auto-cleanup)
- `factory_boy` + `Faker` pra dados sintéticos

### JUnit / Java

- `@BeforeEach` pra setup, `@AfterEach` pra cleanup
- AssertJ (`assertThat(x).isEqualTo(y)`) em vez de Hamcrest/JUnit assertions
- `@ParameterizedTest` + `@CsvSource` pra data-driven
- Mockito: `@Mock` + `@InjectMocks`, `when().thenReturn()`
- `@SpringBootTest` pra integration (não `@RunWith(SpringRunner.class)` legacy)

### Go (testing)

- `t.Run("name", func(t *testing.T) {...})` pra subtests
- Table-driven tests idiomáticos: `[]struct{ name string; ... }{...}`
- `testify/assert` + `testify/require` (require para stops, assert para continua)
- `t.Cleanup()` em vez de defer
- `go test -race` pra detectar data races
- Evitar `time.Sleep` — usar channels ou `time.After` com select

### Rust (cargo test)

- `#[test]` em função, `#[cfg(test)]` em módulo de test
- `#[should_panic]` pra testes que devem panic
- `proptest!` pra property-based testing
- `mockall` pra mocks (auto-generate)
- `tokio::test` pra async runtime, `tokio::test(flavor = "multi_thread")` pra concurrency
- `cargo test --doc` pra doctests

## Quando invocar esta skill

**Ativa quando diff toca:**

- `*.test.{ts,js,tsx,jsx}`, `*.spec.{ts,js,tsx,jsx}`, `*.test.{py}`, `*_test.py`, `*_spec.py`
- `__tests__/**`, `test/**`, `tests/**`, `spec/**`, `e2e/**`
- `Test*.java`, `*Test.java`, `*_test.go`, `*Test.cpp`, `*Test.cs`
- `__snapshots__/**` (muda snapshot = revisar por que)
- `conftest.py`, `pytest.ini`, `jest.config.*`, `vitest.config.*`

**NÃO invocar quando:**

- Diff é puramente código de produção (src/** sem teste)
- Diff é só CI workflow (.github/workflows/*)
- Diff é só configuração de tooling (tsconfig, .eslintrc)

**Heurística automática:** se diff adiciona arquivo em `src/**` sem
matching test file → MAJOR (ver "New files sem teste correspondente" acima).

## Quando chamar outras skills junto

- **Test com secrets/PHI em fixtures:** invocar `security-checklist` (BLOCKER também) + `carespace-hipaa` se WORKSPACE==carespace.
- **Test que valida API contract:** invocar `api-design` (consistency entre test e spec OpenAPI).
- **Test que toca migrations/schema:** invocar `prisma-migrations` (regression em schema changes).
- **Test com React components:** invocar `react-patterns` (RTL queries, accessibility).

## Quem NÃO chama esta skill

- Reviewer agent só invoca esta skill se diff toca test code **OU** se a
  heurística "new files sem teste" trigger. Não invoca se diff é puramente
  src/** sem test changes.
