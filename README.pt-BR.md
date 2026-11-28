# LuaForge - Compilador de um Subconjunto de Lua

*Read in [English](README.md).*

Um compilador escrito em Lua puro que transforma um subconjunto de Lua em **bytecode Lua 5.4 de verdade**, com otimizações opcionais na AST. A saída é um chunk binário padrão que roda no interpretador oficial `lua` 5.4.

## Características

- ✅ **Análise léxica**: tokenização do código-fonte Lua
- ✅ **Análise sintática**: construção da AST (Abstract Syntax Tree)
- ✅ **Otimizações**: constant folding, eliminação de código morto, simplificações peephole
- ✅ **Bytecode Lua 5.4**: gera chunks binários (`.luac`) que podem ser carregados por `lua`, `loadfile` e `load(..., "b")`
- ✅ **Listagem de instruções**: listagem legível opcional (`-S`)
- ✅ **Interface de linha de comando** com níveis de otimização

### Estrutura do projeto
```
LuaForge/
├── luaforge.lua             # Ponto de entrada (CLI)
├── src/
│   ├── lexer/lexer.lua      # Análise léxica
│   ├── parser/parser.lua    # Análise sintática (AST)
│   ├── optimizer/optimizer.lua
│   └── codegen/
│       ├── lua54.lua        # Gerador de bytecode Lua 5.4
│       └── codegen.lua      # Listagem de instruções (-S)
├── examples/                # Programas de exemplo
└── tests/
    ├── run_tests.lua        # Testes do parser/otimizador
    └── bytecode_tests.lua   # Executa o bytecode gerado e compara a saída
```

### Subconjunto de Lua suportado
- Variáveis locais, inclusive atribuição múltipla (`local a, b = f()`)
- Funções globais e locais (`function f()`, `local function f()`), recursão e closures com upvalues
- Controle de fluxo: `if` / `elseif` / `else`, `while`, `for` numérico (com passo), `break`
- Aritmética (`+ - * / // % ^`, `-` unário), concatenação (`..`), tamanho (`#`)
- Operadores de comparação (`== ~= < > <= >=`) e lógicos (`and or not`)
- Literais: números (inteiros e float), strings, booleanos, `nil`
- Tabelas: construtores com lista e com chaves (`{1, 2, x = 3, ["k"] = 4}`), indexação (`t.x`, `t[i]`) e atribuição a campos
- Chamadas de função, inclusive em campos (`string.upper(s)`) e com múltiplos retornos
- `return` com múltiplos valores

Ainda não suportado: chamadas de método (`obj:m()`), funções anônimas (`function() end` como expressão), varargs (`...`), `for ... in` genérico, `repeat`/`until`, `do ... end`, `goto`, atribuição múltipla a variáveis existentes (`a, b = b, a`), operadores bit a bit, strings/comentários longos.

## Requisitos

Lua **5.4** (os chunks gerados usam o formato binário do Lua 5.4 e só carregam no Lua 5.4).

## Uso

### Compilação básica
```bash
lua luaforge.lua compile entrada.lua        # gera entrada.luac
lua entrada.luac                            # executa com o interpretador padrão
```

### Com otimizações
```bash
lua luaforge.lua compile entrada.lua -O 2
```

### Especificar o arquivo de saída
```bash
lua luaforge.lua compile entrada.lua -o saida.luac
```

### Opções
- `-o <arquivo>`: arquivo de saída
- `-O <nível>`: nível de otimização (0-2, padrão 0)
- `-g`: inclui informações de debug (nomes de locais e upvalues)
- `-S`: gera uma listagem legível de instruções em vez de bytecode

### Testes
```bash
lua tests/run_tests.lua
lua tests/bytecode_tests.lua
```
O `bytecode_tests.lua` compila cada programa de teste e cada exemplo, carrega o bytecode resultante no Lua 5.4 e confere se a saída é idêntica à execução do código-fonte original.

## Como funciona

### Fases de compilação
1. **Análise léxica**: código-fonte → tokens
2. **Análise sintática**: tokens → AST
3. **Otimização** (`-O 1` / `-O 2`): transformações na AST
4. **Geração de código**: AST → chunk binário Lua 5.4

### Otimizações
- **Constant folding**: avalia expressões constantes em tempo de compilação (`5 + 3` → `8`)
- **Eliminação de código morto**: remove ramos com condição constante (`if false then ... end`)
- **Simplificações peephole** (`-O 2`): `true and x` → `x`, `false or x` → `x`, `false and x` → `false`, `true or x` → `true`

### Observações sobre o gerador de bytecode
- O gerador é uma versão simplificada do compilador de referência: toda expressão é avaliada em um registrador, então o código é correto, mas não tão compacto quanto o do `luac`.
- Informação de linha não é gerada, então erros em tempo de execução no código compilado não mostram o número da linha.

## Exemplo

```lua
local x = 5 + 3
local y = x * 2
if y > 10 then
    print("Grande")
else
    print("Pequeno")
end
```

```bash
lua luaforge.lua compile exemplo.lua -O 2
lua exemplo.luac      # imprime: Grande
```

## Créditos

**Desenvolvido por: Bypass-dev**
