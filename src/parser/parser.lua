-- Parser module for LuaForge
-- Converts tokens into an Abstract Syntax Tree (AST)

local Parser = {}

-- AST Node Types
local ASTNode = {
    -- Statements
    PROGRAM = "Program",
    FUNCTION_DECLARATION = "FunctionDeclaration",
    VARIABLE_DECLARATION = "VariableDeclaration",
    ASSIGNMENT = "Assignment",
    IF_STATEMENT = "IfStatement",
    WHILE_STATEMENT = "WhileStatement",
    FOR_STATEMENT = "ForStatement",
    RETURN_STATEMENT = "ReturnStatement",
    EXPRESSION_STATEMENT = "ExpressionStatement",
    BREAK_STATEMENT = "BreakStatement",

    -- Expressions
    BINARY_EXPRESSION = "BinaryExpression",
    UNARY_EXPRESSION = "UnaryExpression",
    LITERAL = "Literal",
    IDENTIFIER = "Identifier",
    FUNCTION_CALL = "FunctionCall",
    TABLE_LITERAL = "TableLiteral",
    MEMBER_EXPRESSION = "MemberExpression"
}

Parser.ASTNode = ASTNode

function Parser.new(tokens)
    -- Newlines are not significant in Lua; drop them (and EOF) before parsing
    local filtered = {}
    for _, token in ipairs(tokens) do
        if token.type ~= "NEWLINE" and token.type ~= "EOF" then
            table.insert(filtered, token)
        end
    end

    local parser = {
        tokens = filtered,
        current = 1
    }
    setmetatable(parser, {__index = Parser})
    return parser
end

function Parser:peek(offset)
    offset = offset or 0
    local index = self.current + offset
    if index <= #self.tokens then
        return self.tokens[index]
    end
    return nil
end

function Parser:advance()
    if self.current <= #self.tokens then
        self.current = self.current + 1
    end
end

function Parser:match(...)
    local token = self:peek()
    if not token then return false end

    for _, tokenType in ipairs({...}) do
        if token.type == tokenType then
            return true
        end
    end
    return false
end

function Parser:consume(tokenType, message)
    local token = self:peek()
    if not token or token.type ~= tokenType then
        error(message or ("Expected " .. tokenType .. ", got " .. (token and token.type or "EOF")))
    end
    self:advance()
    return token
end

function Parser:parse()
    local statements = {}

    while self:peek() do
        local stmt = self:parseStatement()
        if stmt then
            table.insert(statements, stmt)
            if stmt.type == ASTNode.RETURN_STATEMENT then
                self:checkBlockEnd(nil)
                break
            end
        end
    end

    return {
        type = ASTNode.PROGRAM,
        body = statements
    }
end

-- 'return' must be the last statement of a block (an optional ';' may follow)
function Parser:checkBlockEnd(terminators)
    if self:check("DELIMITER", ";") then self:advance() end
    local token = self:peek()
    if token and not (token.type == "KEYWORD" and terminators and terminators[token.value]) then
        error("'return' must be the last statement in a block (line " .. tostring(token.line) .. ")")
    end
end

-- Parse statements until one of the given keywords is reached
function Parser:parseBlock(...)
    local terminators = {}
    for _, kw in ipairs({...}) do terminators[kw] = true end

    local body = {}
    while true do
        local token = self:peek()
        if not token then
            error("Unexpected end of input: block not closed")
        end
        if token.type == "KEYWORD" and terminators[token.value] then
            break
        end
        local stmt = self:parseStatement()
        if stmt then
            table.insert(body, stmt)
            if stmt.type == ASTNode.RETURN_STATEMENT then
                self:checkBlockEnd(terminators)
                break
            end
        end
    end
    return body
end

function Parser:parseStatement()
    local token = self:peek()
    if not token then return nil end

    -- Optional ';' statement separator
    if token.type == "DELIMITER" and token.value == ";" then
        self:advance()
        return nil
    end

    if token.type == "KEYWORD" then
        if token.value == "function" then
            return self:parseFunctionDeclaration()
        elseif token.value == "local" then
            return self:parseVariableDeclaration()
        elseif token.value == "if" then
            return self:parseIfStatement()
        elseif token.value == "while" then
            return self:parseWhileStatement()
        elseif token.value == "for" then
            return self:parseForStatement()
        elseif token.value == "return" then
            return self:parseReturnStatement()
        elseif token.value == "break" then
            self:advance()
            return { type = ASTNode.BREAK_STATEMENT }
        end
    end

    -- Try assignment or expression statement
    local expr = self:parseExpression()

    -- Check if it's an assignment
    if self:check("OPERATOR", "=") then
        if expr.type ~= ASTNode.IDENTIFIER and expr.type ~= ASTNode.MEMBER_EXPRESSION then
            error("Invalid assignment target")
        end
        self:advance() -- consume '='
        local value = self:parseExpression()
        return {
            type = ASTNode.ASSIGNMENT,
            left = expr,
            right = value
        }
    end

    if expr.type ~= ASTNode.FUNCTION_CALL then
        error("Syntax error: expression is not a statement (" .. tostring(expr.type) .. ")")
    end

    return {
        type = ASTNode.EXPRESSION_STATEMENT,
        expression = expr
    }
end

function Parser:parseFunctionDeclaration()
    self:expect("KEYWORD", "function")
    local name = self:consume("IDENTIFIER", "Expected function name").value

    self:expect("DELIMITER", "(")
    local params = {}
    if not self:check("DELIMITER", ")") then
        table.insert(params, self:consume("IDENTIFIER", "Expected parameter name").value)
        while self:check("DELIMITER", ",") do
            self:advance()
            table.insert(params, self:consume("IDENTIFIER", "Expected parameter name").value)
        end
    end
    self:expect("DELIMITER", ")")

    local body = self:parseBlock("end")
    self:expect("KEYWORD", "end")

    return {
        type = ASTNode.FUNCTION_DECLARATION,
        name = name,
        params = params,
        body = body
    }
end

function Parser:parseVariableDeclaration()
    self:expect("KEYWORD", "local")

    if self:check("KEYWORD", "function") then
        local decl = self:parseFunctionDeclaration()
        decl.is_local = true
        return decl
    end

    local names = { self:consume("IDENTIFIER", "Expected variable name").value }
    while self:check("DELIMITER", ",") do
        self:advance()
        table.insert(names, self:consume("IDENTIFIER", "Expected variable name").value)
    end

    local inits = {}
    if self:check("OPERATOR", "=") then
        self:advance() -- consume '='
        inits = self:parseExpressionList()
    end

    return {
        type = ASTNode.VARIABLE_DECLARATION,
        names = names,
        inits = inits
    }
end

function Parser:parseIfStatement()
    self:advance() -- consume 'if' or 'elseif'
    local condition = self:parseExpression()
    self:expect("KEYWORD", "then")

    local consequent = self:parseBlock("else", "elseif", "end")

    local alternate = nil
    if self:check("KEYWORD", "elseif") then
        -- 'elseif' is a nested if in the else branch; the nested one consumes the shared 'end'
        alternate = { self:parseIfStatement() }
    else
        if self:check("KEYWORD", "else") then
            self:advance()
            alternate = self:parseBlock("end")
        end
        self:expect("KEYWORD", "end")
    end

    return {
        type = ASTNode.IF_STATEMENT,
        condition = condition,
        consequent = consequent,
        alternate = alternate
    }
end

function Parser:parseWhileStatement()
    self:consume("KEYWORD") -- consume 'while'
    local condition = self:parseExpression()
    self:expect("KEYWORD", "do")
    local body = self:parseBlock("end")
    self:expect("KEYWORD", "end")

    return {
        type = ASTNode.WHILE_STATEMENT,
        condition = condition,
        body = body
    }
end

function Parser:parseForStatement()
    self:consume("KEYWORD") -- consume 'for'
    local variable = self:consume("IDENTIFIER").value
    self:expect("OPERATOR", "=")
    local start = self:parseExpression()
    self:expect("DELIMITER", ",")
    local stop = self:parseExpression()

    local step = nil
    if self:match("DELIMITER") and self:peek().value == "," then
        self:advance()
        step = self:parseExpression()
    end

    self:expect("KEYWORD", "do")
    local body = self:parseBlock("end")
    self:expect("KEYWORD", "end")

    return {
        type = ASTNode.FOR_STATEMENT,
        variable = variable,
        start = start,
        stop = stop,
        step = step,
        body = body
    }
end

function Parser:parseReturnStatement()
    self:expect("KEYWORD", "return")

    local values = {}
    local token = self:peek()
    local ends_block = not token
        or (token.type == "KEYWORD" and (token.value == "end" or token.value == "else" or token.value == "elseif"))
        or (token.type == "DELIMITER" and token.value == ";")
    if not ends_block then
        values = self:parseExpressionList()
    end

    return {
        type = ASTNode.RETURN_STATEMENT,
        values = values
    }
end

-- Expression parsing with operator precedence
local precedence = {
    ["or"] = 1,
    ["and"] = 2,
    ["<"] = 3, [">"] = 3, ["<="] = 3, [">="] = 3, ["~="] = 3, ["=="] = 3,
    [".."] = 4,
    ["+"] = 5, ["-"] = 5,
    ["*"] = 6, ["/"] = 6, ["%"] = 6, ["//"] = 6,
    ["^"] = 7
}

function Parser:parseExpression(minPrec)
    minPrec = minPrec or 0
    local left = self:parsePrimary()

    while true do
        local token = self:peek()
        if not token then break end
        local is_logical = token.type == "KEYWORD" and (token.value == "and" or token.value == "or")
        if token.type ~= "OPERATOR" and not is_logical then break end

        local prec = precedence[token.value]
        if not prec or prec < minPrec then break end

        local op = token.value
        self:advance()

        -- '^' and '..' are right associative
        local right_assoc = (op == "^" or op == "..")
        local right = self:parseExpression(right_assoc and prec or prec + 1)

        left = {
            type = ASTNode.BINARY_EXPRESSION,
            operator = op,
            left = left,
            right = right
        }
    end

    return left
end

-- Helper: is the current token the given type/value?
function Parser:check(tokenType, value)
    local token = self:peek()
    return token ~= nil and token.type == tokenType and token.value == value
end

function Parser:expect(tokenType, value)
    local token = self:peek()
    if not token or token.type ~= tokenType or token.value ~= value then
        local where = token and (" at line " .. tostring(token.line)) or " at end of input"
        error("Expected '" .. value .. "' but got " ..
            (token and (token.type .. " (" .. tostring(token.value) .. ")") or "EOF") .. where)
    end
    self:advance()
    return token
end

-- Parse a comma separated list of expressions
function Parser:parseExpressionList()
    local list = { self:parseExpression() }
    while self:check("DELIMITER", ",") do
        self:advance()
        table.insert(list, self:parseExpression())
    end
    return list
end

function Parser:parseCallArguments()
    self:expect("DELIMITER", "(")
    local args = {}
    if not self:check("DELIMITER", ")") then
        args = self:parseExpressionList()
    end
    self:expect("DELIMITER", ")")
    return args
end

-- Unary operators bind tighter than every binary operator except '^'
local UNARY_PRECEDENCE = 7

function Parser:parsePrimary()
    local token = self:peek()
    if not token then
        error("Unexpected end of input")
    end

    -- Unary operators: -, not, #
    if (token.type == "OPERATOR" and (token.value == "-" or token.value == "#"))
        or (token.type == "KEYWORD" and token.value == "not") then
        self:advance()
        local operand = self:parseExpression(UNARY_PRECEDENCE)
        return {
            type = ASTNode.UNARY_EXPRESSION,
            operator = token.value,
            operand = operand
        }
    end

    if token.type == "NUMBER" then
        self:advance()
        return { type = ASTNode.LITERAL, value = tonumber(token.value), raw = token.value }
    elseif token.type == "STRING" then
        self:advance()
        return { type = ASTNode.LITERAL, value = token.value, raw = token.value }
    elseif token.type == "KEYWORD" and (token.value == "true" or token.value == "false" or token.value == "nil") then
        self:advance()
        local value = nil
        if token.value == "true" then value = true elseif token.value == "false" then value = false end
        return { type = ASTNode.LITERAL, value = value, raw = token.value }
    elseif token.type == "DELIMITER" and token.value == "{" then
        return self:parseTableLiteral()
    end

    -- Prefix expression: Name or parenthesized expression, followed by suffixes
    local expr
    if token.type == "IDENTIFIER" then
        self:advance()
        expr = { type = ASTNode.IDENTIFIER, name = token.value }
    elseif token.type == "DELIMITER" and token.value == "(" then
        self:advance()
        expr = self:parseExpression()
        self:expect("DELIMITER", ")")
    else
        error("Unexpected token: " .. token.type .. " (" .. tostring(token.value) .. ") at line " .. tostring(token.line))
    end

    while true do
        if self:check("DELIMITER", ".") then
            self:advance()
            local name = self:consume("IDENTIFIER", "Expected field name after '.'").value
            expr = {
                type = ASTNode.MEMBER_EXPRESSION,
                object = expr,
                property = { type = ASTNode.LITERAL, value = name, raw = name }
            }
        elseif self:check("DELIMITER", "[") then
            self:advance()
            local key = self:parseExpression()
            self:expect("DELIMITER", "]")
            expr = { type = ASTNode.MEMBER_EXPRESSION, object = expr, property = key }
        elseif self:check("DELIMITER", "(") then
            expr = { type = ASTNode.FUNCTION_CALL, callee = expr, arguments = self:parseCallArguments() }
        else
            break
        end
    end

    return expr
end

function Parser:parseTableLiteral()
    self:expect("DELIMITER", "{")

    local elements = {}  -- positional values
    local fields = {}    -- keyed entries: { key = <expr>, value = <expr> }

    while not self:check("DELIMITER", "}") do
        local token, nextToken = self:peek(), self:peek(1)
        if token.type == "IDENTIFIER" and nextToken and nextToken.type == "OPERATOR" and nextToken.value == "=" then
            self:advance(); self:advance()
            table.insert(fields, {
                type = "TableField",
                key = { type = ASTNode.LITERAL, value = token.value, raw = token.value },
                value = self:parseExpression()
            })
        elseif self:check("DELIMITER", "[") then
            self:advance()
            local key = self:parseExpression()
            self:expect("DELIMITER", "]")
            self:expect("OPERATOR", "=")
            table.insert(fields, { type = "TableField", key = key, value = self:parseExpression() })
        else
            table.insert(elements, self:parseExpression())
        end

        if self:check("DELIMITER", ",") or self:check("DELIMITER", ";") then
            self:advance()
        elseif not self:check("DELIMITER", "}") then
            error("Expected ',' or '}' in table constructor")
        end
    end

    self:expect("DELIMITER", "}")

    return {
        type = ASTNode.TABLE_LITERAL,
        elements = elements,
        fields = fields
    }
end

return Parser