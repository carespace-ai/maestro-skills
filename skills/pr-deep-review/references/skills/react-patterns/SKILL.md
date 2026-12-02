---
name: react-patterns
description: |
  Padrões e antipadrões de React. Use quando revisar código em projetos React —
  verifica hooks rules, memo desnecessário, Context vs props drilling, error
  boundaries, key usage em listas, composition vs inheritance, side effects
  cleanup, TypeScript em componentes.

  Trigger: revisão em carespace-ui ou qualquer projeto com package.json contendo
  react. BLOCKER em hooks violando rules-of-hooks ou memory leaks.
license: MIT
metadata:
  version: "0.1.0"
  author: fabiano
  stack: frontend
---

# React Patterns

Padrões idiomáticos e antipadrões comuns em React. Use em revisão de código pra sinalizar bugs latentes, performance ruim ou violações de convention.

## Rules of Hooks (BLOCKER se violados)

```typescript
// ❌ BLOCKER: hook em condicional
function Component({ isAdmin }) {
  if (isAdmin) {
    const [user, setUser] = useState(null);  // ❌ hook condicional
  }
  // ...
}

// ❌ BLOCKER: hook em loop
function List({ items }) {
  items.forEach(item => {
    const [expanded, setExpanded] = useState(false);  // ❌ hook em loop
  });
}

// ✅ SEMPRE: hooks no top-level
function Component({ isAdmin }) {
  const [user, setUser] = useState(null);  // ✅ sempre no topo
  // ...
}
```

**Regra:** hooks só no top-level, antes de qualquer early return. ESLint plugin `eslint-plugin-react-hooks` deve estar ativo.

## useEffect cleanup (memory leaks)

```typescript
// ❌ MAJOR: subscription sem cleanup
useEffect(() => {
  const sub = eventStream.subscribe(handler);  // ← leak
}, []);

// ✅ CORRETO: cleanup function
useEffect(() => {
  const sub = eventStream.subscribe(handler);
  return () => sub.unsubscribe();
}, []);
```

```typescript
// ❌ MAJOR: AbortController faltando em fetch
useEffect(() => {
  fetch('/api/data').then(setData);  // ← setState após unmount = warning
}, []);

// ✅ CORRETO
useEffect(() => {
  const controller = new AbortController();
  fetch('/api/data', { signal: controller.signal }).then(setData);
  return () => controller.abort();
}, []);
```

## Memo: nem sempre, só quando mede

```typescript
// ❌ MAJOR: useMemo sem motivo mensurável
const expensive = useMemo(() => {
  return a + b;  // operação trivial — useMemo é mais caro que isso
}, [a, b]);

// ❌ MAJOR: useCallback em TODO lugar
const onClick = useCallback(() => { ... }, []);  // ← só vale se passa pra component memoizado filho

// ✅ CORRETO: memo só quando há razão mensurável
// - child component é React.memo
// - lista grande sendo re-renderizada
// - cálculo realmente pesado (>1ms)
```

**Regra:** meça primeiro (React DevTools Profiler). `useMemo`/`useCallback` têm custo próprio.

## Context vs Props Drilling

```typescript
// ❌ MAJOR: Context pra prop drilling de 1 nível
const ThemeContext = createContext();

// Em App.tsx
<ThemeContext.Provider value={theme}>
  <Header>
    <HeaderTitle />  // só ele usa theme
  </Header>
</ThemeContext.Provider>

// ✅ MELHOR: props drilling até 3 níveis é OK
function App() {
  return <Header theme={theme} />;
}
function Header({ theme }) {
  return <HeaderTitle theme={theme} />;  // 1 prop, explícito
}

// Context só vale quando:
// - Valor usado em ≥5 componentes
// - Valor muda frequentemente (ex: user, theme)
// - Props drilling cruzaria 3+ níveis
```

## Key em listas (CRITICAL)

```typescript
// ❌ BLOCKER: key={index} em lista mutável
{items.map((item, index) => (
  <Item key={index} {...item} />
))}
// Problema: reorder → state preservado no item errado

// ❌ MAJOR: key faltando (React warning)
{items.map((item) => (
  <Item {...item} />
))}

// ✅ CORRETO: ID estável
{items.map((item) => (
  <Item key={item.id} {...item} />
))}
```

**Regra:** `key` deve ser ID estável do item (não index, não Math.random()).

## Composition over inheritance

```typescript
// ❌ ERRADO: HOC que vira inferno de wrappers
const EnhancedUser = withAuth(withLogging(withStyles(User)));  // 3 wrappers, props ilegíveis

// ✅ MELHOR: hooks + composition
function UserCard({ userId, onAction }) {
  const user = useUser(userId);  // hook
  const { theme } = useTheme();  // hook
  return <Card theme={theme}>{user.name}</Card>;
}
```

## Error Boundary

```typescript
// ✅ Sempre em rotas/lazy boundaries
class ErrorBoundary extends React.Component {
  state = { hasError: false };
  static getDerivedStateFromError() { return { hasError: true }; }
  componentDidCatch(error, info) { /* report */ }
  render() {
    return this.state.hasError ? <ErrorUI /> : this.props.children;
  }
}

// Em rotas
<Route path="/users" element={
  <ErrorBoundary><UsersPage /></ErrorBoundary>
} />
```

**Regra:** error boundary no nível de rota. Sem isso, exception em componente derruba a app inteira.

## Performance pitfalls

| Antipadrão | Impacto | Fix |
|---|---|---|
| Inline object/array literal em prop | Re-renderiza filho toda vez | `useMemo` ou extrair constante |
| Inline function em prop | Igual ao acima | `useCallback` (com critério) |
| Context value sem `useMemo` | Todos consumers re-renderizam | `useMemo(() => ({ ... }))` |
| Lista grande sem virtualization | Lento com 1000+ items | `react-window` ou `react-virtual` |
| Selectors do Redux inline | Re-render desnecessário | `useSelector` com shallowEqual ou Reselect |

## TypeScript em React

```typescript
// ❌ MAJOR: any em prop
function Card({ data }: { data: any }) { ... }

// ✅ Sempre tipo explícito
interface CardProps {
  data: User;
  onSelect: (id: string) => void;
  loading?: boolean;
}
function Card({ data, onSelect, loading }: CardProps) { ... }

// ❌ MAJOR: missing children type
function Wrapper({ children }) { return <div>{children}</div>; }

// ✅ Tipar children
import { ReactNode } from 'react';
function Wrapper({ children }: { children: ReactNode }) { ... }
```

## Custom hooks

```typescript
// ✅ Convenção: nome começa com 'use'
function useUser(id: string) {
  const [user, setUser] = useState<User | null>(null);
  const [loading, setLoading] = useState(true);
  
  useEffect(() => {
    fetchUser(id).then(u => {
      setUser(u);
      setLoading(false);
    });
  }, [id]);
  
  return { user, loading };
}
```

**Regra:** custom hook = encapsula state + effects. Se não usa hook, não é hook (não comece com `use`).

## Antipadrões comuns

| Antipadrão | Severidade |
|---|---|
| Hook em condicional/loop | **BLOCKER** |
| Missing `key` em lista | **BLOCKER** (warning) |
| Key={index} | MAJOR |
| Missing cleanup em useEffect com sub | MAJOR |
| Fetch sem AbortController | MAJOR |
| `any` em prop type | MAJOR |
| Inline object em prop de component memoizado | MAJOR |
| Context pra 1-2 níveis de drilling | MINOR |
| Missing error boundary em rota | MAJOR |
| `console.log` em produção | MINOR |
| Hardcoded URL/key em componente | **BLOCKER** (secrets) |
| Direct DOM access (`document.querySelector`) | MAJOR |
| setTimeout/setInterval sem cleanup | MAJOR |

## Quando invocar esta skill

- Mudou componente `.tsx`/`.jsx`
- Adicionou novo hook customizado
- Mudou context provider
- Adicionou lazy/loading
- Refatorou lista (keys, virtualization)

## Caveats

- React Server Components (RSC) têm patterns diferentes — esta skill assume client components.
- React 19 introduziu Actions, use(), useOptimistic — patterns diferentes do que tá aqui.
- Atomic Design (atoms/molecules/organisms) é convention de organização, não pattern — `carespace-ui` segue, mas a skill não cobre.
