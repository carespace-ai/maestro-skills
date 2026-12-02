---
name: antd
description: |
  Consulta a API do Ant Design pelo CLI @ant-design/cli, na versão do antd do
  projeto, gastando só a saída de cada consulta. Use ao escrever ou revisar
  código antd, ao tirar dúvida de componente antd, props de Table/Form/Select,
  ConfigProvider, theme token, design token, ou ao migrar antd 4→5→6.
  Gatilhos: antd, Ant Design, componente antd, ConfigProvider, theme token,
  props de Table/Form/Select, migrar antd.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: frontend
  upstream_commit: ba21e188275553f71d44d7deafc89a1a76724eb8
  cli_version: "6.6.6"
---

# antd

Não confie na memória para a API do antd: as props mudam entre 4, 5 e 6.
Consulte o CLI `@ant-design/cli`, que traz os metadados do antd 4/5/6 offline.
A skill oficial completa está em `references/upstream-SKILL.md` (lint, usage,
env, bug report); leia só se precisar de um desses comandos.

## 1. Descubra a versão do antd do projeto

Rode na raiz do projeto (ou do pacote, em monorepo):

```bash
node -p "require('antd/package.json').version"          # versão instalada
grep '"antd"' package.json                               # fallback: faixa declarada
```

Passe **sempre** `--version <x.y.z>` em toda consulta. Sem ela o CLI responde
com o antd 6, e a prop que ele mostra pode não existir no seu projeto.

## 2. Como chamar o CLI

```bash
export NO_UPDATE_CHECK=1 ANTD_NO_AUTO_REPORT=1
command -v antd >/dev/null || antd() { npx -y @ant-design/cli@6.6.6 "$@"; }
```

- Use `antd` se estiver no PATH; senão `npx -y @ant-design/cli@6.6.6`
  (a primeira chamada baixa o pacote, ~6 s).
- Sempre com `NO_UPDATE_CHECK=1` e `ANTD_NO_AUTO_REPORT=1`.
- Ignore avisos de "Update available". Não rode `antd upgrade`.
- Não rode `npm install -g` sem pedir ao usuário.
- Não sugira `antd bug`/`antd bug-cli` a menos que o usuário peça.

## 3. Ordem de consulta (da mais barata para a mais cara)

Pare no primeiro passo que responder a dúvida. `V` é a versão do passo 1.

| # | Comando | Para quê | Tamanho típico (Table, 5.27.5) |
|---|---|---|---|
| 1 | `antd info <C> --version V --format markdown` | props, tipos, default, "since" | ~5,8 KB |
| 2 | `antd demo <C> --version V` → `antd demo <C> <nome> --version V` | lista os demos; depois pega **um** | ~5,2 KB / ~1,4 KB |
| 3 | `antd semantic <C> --version V --format markdown` | partes do DOM para `classNames`/`styles` | pequeno |
| 4 | `antd token <C> --version V --format markdown` | tokens de componente para o tema | ~1,1 KB |
| 5 | `antd doc <C> --version V` | doc inteira — **último recurso** | ~21 KB |

- Prefira `--format markdown`: sai com cerca de metade do tamanho do JSON
  (Table: 5,8 KB contra 13,3 KB).
- No passo 2, nunca peça todos os demos; liste e escolha um pelo nome.
- `semantic` responde "No semantic structure data" quando a versão não tem
  semantic DOM para aquele componente (ex.: Table no 5.x). Nesse caso, siga
  com `className`/`style` ou tokens.
- Para listar componentes: `antd list --version V --format markdown`.

### Migração entre versões

```bash
antd migrate 4 5 --format markdown                      # checklist completo
antd migrate 4 5 --component Select --format markdown   # um componente
antd changelog 4.24.0 5.0.0 Select --format markdown    # o que mudou
```

Depois de migrar, `antd lint <arquivos> --only deprecated` (ou `--diff` para só os arquivos alterados).

## 4. Tema do projeto antes de qualquer cor

Antes de escolher cor, fonte, espaçamento ou raio, ache o tema do projeto:

```bash
grep -rn --include='*.ts*' --include='*.js*' -e 'ConfigProvider' -e 'colorPrimary' src | head
```

- Use os tokens do tema (`theme.useToken()`, `token.colorPrimary`,
  `token.borderRadius`, tokens de componente em `theme.components`).
- Nunca escreva valor solto (`#1677ff`, `8px`, `14px`) quando existe token.
- Mudança visual global vai no `ConfigProvider theme={...}`, não em CSS
  sobrescrevendo `.ant-*`.

## 5. Nunca use

- `llms-full.txt` (~525k tokens) nem páginas inteiras de componente da web
  (`table.md` ~38k tokens). Elas documentam só o antd 6.
- O MCP do antd (`antd mcp`): custa schemas em toda chamada ao modelo e não
  respeita a versão por chamada. O CLI cobre o mesmo conteúdo.
- `antd design.md`: descreve só a linguagem visual do antd 6. Em projeto 4/5,
  ignore.

## 6. Ativar num projeto

Para a skill ir junto com o repositório (OpenHands Cloud, outros devs):

```bash
~/Work/ai-env/skills/universal/antd/bin/enable-in-project.sh <caminho-do-repo>
```

O script copia esta skill para `<repo>/.agents/skills/antd/` e
`<repo>/.claude/skills/antd/`, instala o CLI no `<repo>/.openhands/setup.sh`
e registra a versão do antd no `<repo>/AGENTS.md`. É idempotente, mostra o
diff e não faz commit.
