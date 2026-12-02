# antd

Skill que dá aos agentes a API do Ant Design pelo CLI oficial
[`@ant-design/cli`](https://github.com/ant-design/ant-design-cli), sempre na
versão do antd do projeto (4, 5 ou 6), gastando o mínimo de tokens.

- `SKILL.md` — nossa versão enxuta (versão do projeto, ordem de consulta,
  tema do projeto). É o que os harnesses carregam.
- `references/upstream-SKILL.md` + `references/LICENSE` — a skill oficial
  (MIT), sem edição, com o commit de origem no topo.
- `bin/enable-in-project.sh` — leva a skill para dentro de um repositório.

## Por que CLI e não MCP nem llms.txt

- **Skill + CLI.** No OpenHands a skill fica parada só com nome e descrição
  (~100 tokens) e carrega inteira (~2,4k tokens) apenas quando usada. Cada
  consulta ao CLI paga só a própria saída: `antd info Button --version 5.27.5
  --format markdown` sai com 1,5 KB.
- **MCP do antd, não.** No OpenHands ele manda ~1,3k tokens de schemas em toda
  chamada ao modelo, tem timeout fixo de 30 s na subida (um `npx` frio de
  29 MB pode estourar e a conversa segue sem as tools, em silêncio), não aceita
  versão por chamada e não tem configuração por repositório.
- **llms-full.txt e páginas de componente, nunca.** `llms-full.txt` tem ~525k
  tokens e `table.md` sozinho ~38k, e os dois documentam só o antd 6.

## Atualizar a partir do upstream

```bash
git clone --depth 1 https://github.com/ant-design/ant-design-cli /tmp/antd-cli
cd /tmp/antd-cli && git log -1 --format='%H %cs' && grep '"version"' package.json
```

1. Recrie `references/upstream-SKILL.md` com o cabeçalho (commit, data) e o
   `skills/antd/SKILL.md` novo; copie o `LICENSE`.
2. Leia o diff do upstream e leve para o nosso `SKILL.md` só o que mudar
   comandos ou flags.
3. Se a versão do CLI mudou, troque `6.6.6` em `SKILL.md` (texto e
   `metadata.cli_version`), `metadata.upstream_commit` e `ANTD_CLI_VERSION`
   no topo de `bin/enable-in-project.sh`.
4. Rode de novo `enable-in-project.sh` nos repos onde a skill está ativada.

## Instalar e ativar num projeto

Globalmente, a skill entra com o resto das universais: `./setup.sh` no ai-env
cria os symlinks (`~/.agents/skills/antd`, `~/.claude/skills/antd`, …).

Dentro de um repositório (para OpenHands Cloud e para o time):

```bash
~/Work/ai-env/skills/universal/antd/bin/enable-in-project.sh <caminho-do-repo>
```

Copia a skill para `.agents/skills/antd/` e `.claude/skills/antd/`, instala o
CLI no `.openhands/setup.sh` e registra a versão do antd no `AGENTS.md`, entre
marcadores. Rodar de novo atualiza sem duplicar. Mostra o diff; o commit fica
com você.
