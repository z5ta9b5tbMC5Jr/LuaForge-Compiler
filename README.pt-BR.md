# LuaForge - Compilador de Lua 5.4 em Lua Puro

*Read in [English](README.md).*

Um compilador escrito em Lua puro que transforma código-fonte Lua 5.4 em **bytecode Lua 5.4 de verdade**, com otimizações opcionais na AST. A saída é um chunk binário padrão que roda no interpretador oficial `lua` 5.4, e o LuaForge consegue compilar o próprio código-fonte.

## Características

- ✅ **Análise léxica**: todos os tokens do Lua 5.4 (strings e comentários longos, todas as sequências de escape, números hexadecimais e com expoente)
- ✅ **Análise sintática**: AST que cobre toda a gramática do Lua 5.4
- ✅ **Otimizações**: constant folding, eliminação de código morto, simplificações peephole
- ✅ **Bytecode Lua 5.4**: gera chunks binários (`.luac`) que podem ser carregados por `lua`, `loadfile` e `load(..., "b")`
- ✅ **Informação de debug**: números de linha e nomes de variáveis, para os erros apontarem a linha certa
- ✅ **Disassembler**: listagem legível das instruções (`-S`), parecida com `luac -l -l`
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
│       └── codegen.lua      # Disassembler / listagem de instruções (-S)
├── examples/                # Programas de exemplo
└── tests/
    ├── run_tests.lua        # Testes do parser/otimizador
    └── bytecode_tests.lua   # Executa o bytecode gerado e compara a saída
```

### Linguagem suportada
Toda a sintaxe do Lua 5.4:
- Variáveis locais com atributos (`local x <const>`, `local f <close>`) e atribuição múltipla (`a, b = b, a`)
- Funções: globais, locais, anônimas (`function() end`), métodos (`function obj:m()`, `function a.b.c()`), varargs (`...`), closures e upvalues
- Chamadas de método (`obj:m()`) e açúcar sintático de chamada (`f"str"`, `f{...}`)
- Controle de fluxo: `if`/`elseif`/`else`, `while`, `repeat`/`until`, `do ... end`, `for` numérico, `for ... in` genérico, `break`, `goto` e labels
- Todos os operadores: aritméticos (`+ - * / // % ^`), bit a bit (`& | ~ << >>`, `~` unário), concatenação, tamanho, comparação e lógicos, com as regras de precedência oficiais
- Tabelas: construtores com lista e com chaves, indexação e atribuição a campos
- `return` com múltiplos valores, `_ENV` como local ou upvalue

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
- `-s`: remove a informação de debug (arquivo menor, erros sem número de linha)
- `-S`: gera uma listagem legível das instruções em vez de bytecode
- `-g`: aceito por compatibilidade; a informação de debug já é incluída por padrão

### Testes
```bash
lua tests/run_tests.lua
lua tests/bytecode_tests.lua
```
O `bytecode_tests.lua` compila cada programa de teste e cada exemplo, carrega o bytecode resultante no Lua 5.4 e confere se a saída (inclusive mensagens de erro e números de linha) é idêntica à execução do código-fonte original. Ele também verifica se programas inválidos são rejeitados e se o compilador consegue compilar a si mesmo.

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

As otimizações nunca mudam o comportamento do programa: regras que mudariam (por exemplo `x * 0` → `0`, que está errada para `inf` ou para chamadas de função) não são aplicadas.

### Observações sobre o gerador de bytecode
- O gerador é uma versão simplificada do compilador de referência: toda expressão é avaliada em um registrador, então o código é correto, mas menos compacto que o do `luac` (por exemplo, não usa as instruções especializadas `ADDK`/`GETFIELD`).
- Variáveis `<const>` são verificadas em tempo de compilação, mas armazenadas como locais comuns.

## Exemplo

```lua
local Point = {}
Point.__index = Point

function Point.new(x, y)
    return setmetatable({ x = x, y = y }, Point)
end

function Point:length()
    return math.sqrt(self.x ^ 2 + self.y ^ 2)
end

for _, p in ipairs({ Point.new(3, 4), Point.new(6, 8) }) do
    print(p:length())
end
```

```bash
lua luaforge.lua compile point.lua -O 2
lua point.luac      # imprime: 5.0 e 10.0
```

## Créditos

**Desenvolvido por: Bypass-dev**
