---
name: prisma-migrations
description: |
  Segurança e patterns de migrations Prisma. Use quando revisar mudanças em
  prisma/schema.prisma ou pastas prisma/migrations/ — verifica NOT NULL safety,
  drop column, rename, seed compatibility, type-safe queries, transactions,
  N+1 prevention.

  Trigger: revisão em projeto com prisma/schema.prisma ou @prisma/client.
  BLOCKER se migration pode quebrar produção ou perder dados.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: backend
---

# Prisma Migrations — Safety & Patterns

Revisão focada em **safety** de migrations Prisma. Mudanças de schema podem causar data loss em produção se mal feitas.

## BLOCKER patterns (data loss / quebra de produção)

### Adicionar coluna NOT NULL sem default

```prisma
// ❌ BLOCKER
model User {
  email    String  // ← nova coluna, NOT NULL, sem default
  name     String?
}

// Migration gerada:
// ALTER TABLE "User" ADD COLUMN "email" TEXT NOT NULL;
//                          ^^^^^^^ FALHA se tabela já tem rows
```

```prisma
// ✅ CORRETO (multi-step)
// Step 1: adicionar nullable
model User {
  email    String?  // nullable
  name     String?
}
// Migration: ALTER TABLE "User" ADD COLUMN "email" TEXT;

// Step 2: backfill em script SQL (não Prisma) ou via app
// Step 3: tornar NOT NULL (Prisma gera)
// ALTER TABLE "User" ALTER COLUMN "email" SET NOT NULL;
```

**Regra:** colunas novas com dados existentes → multi-migration com backfill explícito.

### Drop column sem backup

```prisma
// ❌ BLOCKER
model User {
  // campo 'legacyField' removido
}

// Migration: ALTER TABLE "User" DROP COLUMN "legacyField";
//                                          ^^^^^^^^ DATA LOSS IRREVERSÍVEL
```

```prisma
// ✅ CORRETO
// Step 1: marcar como @ignore no schema (não dropar ainda)
// model User {
//   legacyField String? @ignore
// }

// Step 2: rodar app por N dias validando que nada lê mais
// Step 3: drop explicit + migration manual
```

**Regra:** nunca dropar coluna em migration única. Marque `@ignore` primeiro, valide em prod, dropar depois.

### Renomear coluna

```prisma
// ❌ BLOCKER
model User {
  fullName String  // renomeado de 'name'
}

// Prisma gera: DROP COLUMN "name" + ADD COLUMN "fullName"
//                              ^^^^^^^^ DATA LOSS
```

```prisma
// ✅ CORRETO: rename explícito no migration
// 1. Editar migration manualmente:
//    ALTER TABLE "User" RENAME COLUMN "name" TO "fullName";
// 2. Atualizar schema.prisma
// 3. NÃO usar `prisma migrate dev` (regenera)
```

**Regra:** rename de coluna → editar SQL da migration manualmente, **nunca** deixar Prisma gerar.

### Mudar tipo sem considerar dados existentes

```prisma
// ❌ SUSPEITO
model User {
  age Int  // era String antes — pode falhar se valores não-numéricos
}
```

Verificar se migration falha em produção com dados reais. Se possível, rodar migration em staging primeiro.

## MAJOR patterns

### Adicionar índice único sem verificar duplicatas

```prisma
// ❌ MAJOR
model User {
  cpf String @unique  // novo unique constraint
}
// Migration: CREATE UNIQUE INDEX ...
//                        ^^^^^^^ FALHA se há duplicatas
```

```prisma
// ✅ CORRETO
// 1. Script de dedup primeiro (remover/normalizar duplicatas)
// 2. Só então adicionar @unique
```

### Cascade delete sem pensar

```prisma
// ❌ MAJOR se cascading pra dados críticos
model Post {
  author   User   @relation(onDelete: Cascade)
  comments Comment[]
}

// Apagar User → deleta todos os Posts. Confirm se é intencional.
```

### Falta de transaction em multi-write

```typescript
// ❌ ERRADO
async transfer(fromId: string, toId: string, amount: number) {
  await this.account.update({ where: { id: fromId }, data: { balance: { decrement: amount } } });
  await this.account.update({ where: { id: toId }, data: { balance: { increment: amount } } });
  // Se segunda chamada falha, primeira já executou → inconsistency
}

// ✅ CORRETO
async transfer(fromId: string, toId: string, amount: number) {
  return this.prisma.$transaction([
    this.account.update({ where: { id: fromId }, data: { balance: { decrement: amount } } }),
    this.account.update({ where: { id: toId }, data: { balance: { increment: amount } } }),
  ]);
}
```

## Padrões de query (sempre MAJOR se violados)

### N+1 queries

```typescript
// ❌ N+1
const users = await this.prisma.user.findMany();
for (const user of users) {
  user.posts = await this.prisma.post.findMany({ where: { authorId: user.id } });
  // 1 + N queries
}

// ✅ Correto: include
const users = await this.prisma.user.findMany({
  include: { posts: true }
});
// 1 query (com JOIN)
```

### Missing `select` (over-fetching)

```typescript
// ❌ Puxa TUDO incluindo campos sensíveis
const users = await this.prisma.user.findMany();

// ✅ Select explícito
const users = await this.prisma.user.findMany({
  select: { id: true, email: true, name: true }
});
```

### Falta de paginação em listagens

```typescript
// ❌ Puxa tabela inteira
const allUsers = await this.prisma.user.findMany();

// ✅ Sempre paginar
const users = await this.prisma.user.findMany({
  take: 50,
  skip: page * 50,
});
```

## Seed safety

```typescript
// ✅ Idempotent seed (não duplica em re-run)
async function seed(prisma: PrismaClient) {
  const exists = await prisma.user.findUnique({ where: { email: 'admin@example.com' } });
  if (exists) return;  // ← guard
  
  await prisma.user.create({ data: { email: 'admin@example.com', role: 'admin' } });
}
```

**Regra:** seeds devem ser idempotentes. Re-rodar `prisma db seed` não pode duplicar dados.

## Quando invocar esta skill

- Mudou `prisma/schema.prisma`
- Criou/alterou migration em `prisma/migrations/`
- Mudou query Prisma com loop/foreach (suspeito de N+1)
- Mudou seed em `prisma/seed.ts`
- Adicionou índice / unique / cascade

## Workflow de migration segura

1. **Dev**: `prisma migrate dev` (gera migration + aplica localmente)
2. **Inspeção**: ler o SQL gerado (sempre!)
3. **Staging**: aplicar em staging com dados realistas
4. **Backup**: snapshot do banco de prod antes de aplicar
5. **Prod**: `prisma migrate deploy` (não `dev`)
6. **Monitor**: logs de erro após aplicar

## Caveats

- **Prisma não é perfeito** — ele detecta rename como drop+add. Renames precisam ser editados manualmente.
- **PostgreSQL features** (partial indexes, GIN, etc.) precisam de migration manual.
- **Backfills em prod** devem ser feitos com cuidado (lock contention).
- **Seeds com dados reais** nunca vão pra prod — só fixtures de dev/test.
