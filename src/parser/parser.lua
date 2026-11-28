-- Parser module for LuaForge
-- Converts tokens into an Abstract Syntax Tree (AST) following the Lua 5.4
-- grammar. Every node carries the source `line` where it starts.
--
-- Statements
--   Program             { body }
--   VariableDeclaration { names, attribs, inits }      local a <const>, b = ...
--   LocalFunction       { name, func }                 local function f() end
--   Assignment          { targets, values }            a, t.x = 1, 2 / function a.b() end
--   ExpressionStatement { expression }                 f(), obj:m()
--   IfStatement         { condition, consequent, alternate }
--   WhileStatement      { condition, body }
--   RepeatStatement     { body, condition }
--   DoStatement         { body }
--   ForStatement        { variable, start, stop, step, body }
--   ForInStatement      { names, exprs, body }
--   ReturnStatement     { values }
--   BreakStatement      {}
--   GotoStatement       { label }
--   LabelStatement      { name, at_end }
-- Expressions
--   Literal             { value }                      nil, true, 1, "s"
--   Vararg              {}                             ...
--   Identifier          { name }
--   MemberExpression    { object, property }           t.x, t[k]
--   FunctionCall        { callee, arguments }
--   MethodCall          { object, method, arguments }  obj:m(...)
--   FunctionExpression  { params, is_vararg, body, name }
--   TableLiteral        { items = { {value} | {key, value} } }
--   BinaryExpression    { operator, left, right }
--   UnaryExpression     { operator, operand }
--   Paren               { expression }                 (f()) truncates to one value

local Parser = {}

local ASTNode = {
    PROGRAM = "Program",
    VARIABLE_DECLARATION = "VariableDeclaration",
    LOCAL_FUNCTION = "LocalFunction",
    ASSIGNMENT = "Assignment",
    EXPRESSION_STATEMENT = "ExpressionStatement",
    IF_STATEMENT = "IfStatement",
    WHILE_STATEMENT = "WhileStatement",
    REPEAT_STATEMENT = "RepeatStatement",
    DO_STATEMENT = "DoStatement",
    FOR_STATEMENT = "ForStatement",
    FOR_IN_STATEMENT = "ForInStatement",
    RETURN_STATEMENT = "ReturnStatement",
    BREAK_STATEMENT = "BreakStatement",
    GOTO_STATEMENT = "GotoStatement",
    LABEL_STATEMENT = "LabelStatement",

    LITERAL = "Literal",
    VARARG = "Vararg",
    IDENTIFIER = "Identifier",
    MEMBER_EXPRESSION = "MemberExpression",
    FUNCTION_CALL = "FunctionCall",
    METHOD_CALL = "MethodCall",
    FUNCTION_EXPRESSION = "FunctionExpression",
    TABLE_LITERAL = "TableLiteral",
    BINARY_EXPRESSION = "BinaryExpression",
    UNARY_EXPRESSION = "UnaryExpression",
    PAREN = "Paren",
}

Parser.ASTNode = ASTNode

-- Binary operator priorities {left, right} (lparser.c)
local BINARY_PRIORITY = {
    ["+"] = { 10, 10 }, ["-"] = { 10, 10 },
    ["*"] = { 11, 11 }, ["%"] = { 11, 11 },
    ["^"] = { 14, 13 },                       -- right associative
    ["/"] = { 11, 11 }, ["//"] = { 11, 11 },
    ["&"] = { 6, 6 }, ["|"] = { 4, 4 }, ["~"] = { 5, 5 },
    ["<<"] = { 7, 7 }, [">>"] = { 7, 7 },
    [".."] = { 9, 8 },                        -- right associative
    ["=="] = { 3, 3 }, ["<"] = { 3, 3 }, ["<="] = { 3, 3 },
    ["~="] = { 3, 3 }, [">"] = { 3, 3 }, [">="] = { 3, 3 },
    ["and"] = { 2, 2 }, ["or"] = { 1, 1 },
}
local UNARY_PRIORITY = 12

function Parser.new(tokens)
    local filtered = {}
    for _, token in ipairs(tokens) do
        if token.type ~= "EOF" and token.type ~= "NEWLINE" then
            table.insert(filtered, token)
        end
    end

    local parser = {
        tokens = filtered,
        current = 1,
        vararg_stack = { true },   -- the main chunk is a vararg function
    }
    setmetatable(parser, {__index = Parser})
    return parser
end

---------------------------------------------------------------------------
-- Token helpers
---------------------------------------------------------------------------
function Parser:peek(offset)
    return self.tokens[self.current + (offset or 0)]
end

function Parser:advance()
    local token = self.tokens[self.current]
    self.current = self.current + 1
    return token
end

function Parser:line()
    local token = self:peek() or self.tokens[#self.tokens]
    return token and token.line or 0
end

function Parser:error(message, token)
    token = token or self:peek()
    local near = token and ("'" .. tostring(token.value) .. "'") or "<eof>"
    local line = token and token.line or self:line()
    error(("%s near %s at line %d"):format(message, near, line), 0)
end

-- Is the current token the given keyword or symbol?
function Parser:check(value)
    local token = self:peek()
    return token ~= nil and token.value == value
        and (token.type == "KEYWORD" or token.type == "OPERATOR" or token.type == "DELIMITER")
end

function Parser:accept(value)
    if self:check(value) then
        return self:advance()
    end
end

function Parser:expect(value)
    if not self:check(value) then
        self:error("'" .. value .. "' expected")
    end
    return self:advance()
end

-- Expects the closing keyword of a construct opened at `line`
function Parser:expect_match(value, opener, line)
    if not self:check(value) then
        local token = self:peek()
        if token == nil or token.line ~= line then
            self:error(("'%s' expected (to close '%s' at line %d)"):format(value, opener, line))
        end
        self:error("'" .. value .. "' expected")
    end
    return self:advance()
end

function Parser:name()
    local token = self:peek()
    if not token or token.type ~= "IDENTIFIER" then
        self:error("<name> expected")
    end
    self:advance()
    return token.value
end

-- Tokens that end a block
function Parser:block_follow(with_until)
    local token = self:peek()
    if not token then return true end
    if token.type ~= "KEYWORD" then return false end
    local v = token.value
    return v == "else" or v == "elseif" or v == "end" or (with_until and v == "until")
end

---------------------------------------------------------------------------
-- Blocks and statements
---------------------------------------------------------------------------
function Parser:parse()
    local body = self:block()
    if self:peek() then
        self:error("'<eof>' expected")
    end
    return { type = ASTNode.PROGRAM, body = body, line = 0 }
end

function Parser:block()
    local body = {}
    while not self:block_follow(true) do
        if self:check("return") then
            table.insert(body, self:return_statement())
            break
        end
        local stmt = self:statement()
        if stmt then table.insert(body, stmt) end
    end
    return body
end

function Parser:statement()
    local token = self:peek()
    local line = token.line

    if self:accept(";") then
        return nil
    elseif self:check("if") then
        return self:if_statement()
    elseif self:accept("while") then
        local condition = self:expression()
        self:expect("do")
        local body = self:block()
        self:expect_match("end", "while", line)
        return { type = ASTNode.WHILE_STATEMENT, condition = condition, body = body, line = line }
    elseif self:accept("do") then
        local body = self:block()
        self:expect_match("end", "do", line)
        return { type = ASTNode.DO_STATEMENT, body = body, line = line }
    elseif self:check("for") then
        return self:for_statement()
    elseif self:accept("repeat") then
        local body = self:block()
        self:expect_match("until", "repeat", line)
        local condition = self:expression()
        return { type = ASTNode.REPEAT_STATEMENT, body = body, condition = condition, line = line }
    elseif self:accept("function") then
        return self:function_statement(line)
    elseif self:accept("local") then
        if self:accept("function") then
            local name = self:name()
            local func = self:function_body(line, false, name)
            return { type = ASTNode.LOCAL_FUNCTION, name = name, func = func, line = line }
        end
        return self:local_statement(line)
    elseif self:accept("::") then
        local name = self:name()
        self:expect("::")
        -- Skip no-op statements to know whether the label ends the block
        while self:accept(";") do end
        return { type = ASTNode.LABEL_STATEMENT, name = name, at_end = self:block_follow(false), line = line }
    elseif self:accept("break") then
        return { type = ASTNode.BREAK_STATEMENT, line = line }
    elseif self:accept("goto") then
        return { type = ASTNode.GOTO_STATEMENT, label = self:name(), line = line }
    end

    return self:expression_statement()
end

function Parser:if_statement()
    local line = self:line()
    self:advance() -- 'if' or 'elseif'
    local condition = self:expression()
    self:expect("then")
    local consequent = self:block()

    local alternate = nil
    if self:check("elseif") then
        -- 'elseif' is a nested if in the else branch sharing our 'end'
        alternate = { self:if_statement() }
        return { type = ASTNode.IF_STATEMENT, condition = condition,
                 consequent = consequent, alternate = alternate, line = line }
    end
    if self:accept("else") then
        alternate = self:block()
    end
    self:expect_match("end", "if", line)
    return { type = ASTNode.IF_STATEMENT, condition = condition,
             consequent = consequent, alternate = alternate, line = line }
end

function Parser:for_statement()
    local line = self:line()
    self:expect("for")
    local first = self:name()

    if self:accept("=") then
        local start = self:expression()
        self:expect(",")
        local stop = self:expression()
        local step = nil
        if self:accept(",") then step = self:expression() end
        self:expect("do")
        local body = self:block()
        self:expect_match("end", "for", line)
        return { type = ASTNode.FOR_STATEMENT, variable = first, start = start,
                 stop = stop, step = step, body = body, line = line }
    end

    local names = { first }
    while self:accept(",") do table.insert(names, self:name()) end
    if not self:check("in") then self:error("'=' or 'in' expected") end
    self:advance()
    local exprs = self:expression_list()
    self:expect("do")
    local body = self:block()
    self:expect_match("end", "for", line)
    return { type = ASTNode.FOR_IN_STATEMENT, names = names, exprs = exprs, body = body, line = line }
end

-- function a.b.c:m(params) body end
function Parser:function_statement(line)
    local name_line = self:line()
    local name = self:name()
    local target = { type = ASTNode.IDENTIFIER, name = name, line = name_line }
    local full_name = name
    local is_method = false

    while self:check(".") or self:check(":") do
        local sep = self:advance().value
        local field = self:name()
        full_name = full_name .. sep .. field
        target = {
            type = ASTNode.MEMBER_EXPRESSION,
            object = target,
            property = { type = ASTNode.LITERAL, value = field, line = name_line },
            line = name_line
        }
        if sep == ":" then
            is_method = true
            break
        end
    end

    local func = self:function_body(line, is_method, full_name)
    return { type = ASTNode.ASSIGNMENT, targets = { target }, values = { func }, line = line }
end

-- Parses '(' params ')' block 'end'
function Parser:function_body(line, is_method, name)
    local params = {}
    if is_method then table.insert(params, "self") end
    local is_vararg = false

    self:expect("(")
    if not self:check(")") then
        repeat
            if self:accept("...") then
                is_vararg = true
                break
            end
            table.insert(params, self:name())
        until not self:accept(",")
    end
    self:expect(")")

    table.insert(self.vararg_stack, is_vararg)
    local body = self:block()
    table.remove(self.vararg_stack)
    local end_line = self:line()
    self:expect_match("end", "function", line)

    return {
        type = ASTNode.FUNCTION_EXPRESSION,
        params = params,
        is_vararg = is_vararg,
        body = body,
        name = name,
        line = line,
        end_line = end_line
    }
end

function Parser:local_statement(line)
    local names, attribs = {}, {}
    repeat
        table.insert(names, self:name())
        local attrib = ""
        if self:accept("<") then
            attrib = self:name()
            if attrib ~= "const" and attrib ~= "close" then
                self:error("unknown attribute '" .. attrib .. "'")
            end
            self:expect(">")
        end
        table.insert(attribs, attrib)
    until not self:accept(",")

    local inits = {}
    if self:accept("=") then
        inits = self:expression_list()
    end

    return { type = ASTNode.VARIABLE_DECLARATION, names = names, attribs = attribs,
             inits = inits, line = line }
end

function Parser:return_statement()
    local line = self:line()
    self:expect("return")
    local values = {}
    if not self:block_follow(true) and not self:check(";") then
        values = self:expression_list()
    end
    self:accept(";")
    if not self:block_follow(true) then
        self:error("'return' must be the last statement in a block")
    end
    return { type = ASTNode.RETURN_STATEMENT, values = values, line = line }
end

function Parser:expression_statement()
    local line = self:line()
    local expr = self:suffixed_expression()

    if self:check("=") or self:check(",") then
        local targets = { expr }
        while self:accept(",") do
            table.insert(targets, self:suffixed_expression())
        end
        for _, target in ipairs(targets) do
            if target.type ~= ASTNode.IDENTIFIER and target.type ~= ASTNode.MEMBER_EXPRESSION then
                self:error("syntax error (cannot assign to this expression)")
            end
        end
        self:expect("=")
        local values = self:expression_list()
        return { type = ASTNode.ASSIGNMENT, targets = targets, values = values, line = line }
    end

    if expr.type ~= ASTNode.FUNCTION_CALL and expr.type ~= ASTNode.METHOD_CALL then
        self:error("syntax error (expression is not a statement)")
    end
    return { type = ASTNode.EXPRESSION_STATEMENT, expression = expr, line = line }
end

---------------------------------------------------------------------------
-- Expressions
---------------------------------------------------------------------------
function Parser:expression_list()
    local list = { self:expression() }
    while self:accept(",") do
        table.insert(list, self:expression())
    end
    return list
end

function Parser:expression(limit)
    limit = limit or 0
    local left
    local token = self:peek()
    if token and ((token.type == "OPERATOR" and (token.value == "-" or token.value == "#" or token.value == "~"))
        or (token.type == "KEYWORD" and token.value == "not")) then
        self:advance()
        local operand = self:expression(UNARY_PRIORITY)
        left = { type = ASTNode.UNARY_EXPRESSION, operator = token.value, operand = operand, line = token.line }
    else
        left = self:simple_expression()
    end

    while true do
        token = self:peek()
        if not token or (token.type ~= "OPERATOR" and token.type ~= "KEYWORD") then break end
        local priority = BINARY_PRIORITY[token.value]
        if not priority or priority[1] <= limit then break end
        self:advance()
        local right = self:expression(priority[2])
        left = { type = ASTNode.BINARY_EXPRESSION, operator = token.value,
                 left = left, right = right, line = token.line }
    end

    return left
end

function Parser:simple_expression()
    local token = self:peek()
    if not token then self:error("unexpected end of input") end
    local line = token.line

    if token.type == "NUMBER" then
        self:advance()
        return { type = ASTNode.LITERAL, value = tonumber(token.value), raw = token.value, line = line }
    elseif token.type == "STRING" then
        self:advance()
        return { type = ASTNode.LITERAL, value = token.value, raw = token.value, line = line }
    elseif self:accept("nil") then
        return { type = ASTNode.LITERAL, value = nil, raw = "nil", line = line }
    elseif self:accept("true") then
        return { type = ASTNode.LITERAL, value = true, raw = "true", line = line }
    elseif self:accept("false") then
        return { type = ASTNode.LITERAL, value = false, raw = "false", line = line }
    elseif self:check("...") then
        if not self.vararg_stack[#self.vararg_stack] then
            self:error("cannot use '...' outside a vararg function")
        end
        self:advance()
        return { type = ASTNode.VARARG, line = line }
    elseif self:check("{") then
        return self:table_constructor()
    elseif self:accept("function") then
        return self:function_body(line, false, nil)
    end
    return self:suffixed_expression()
end

function Parser:primary_expression()
    local token = self:peek()
    if token and token.type == "IDENTIFIER" then
        self:advance()
        return { type = ASTNode.IDENTIFIER, name = token.value, line = token.line }
    elseif self:accept("(") then
        local expr = self:expression()
        self:expect_match(")", "(", token.line)
        return { type = ASTNode.PAREN, expression = expr, line = token.line }
    end
    self:error("unexpected symbol")
end

-- Call arguments: '(' [explist] ')' | tableconstructor | String
function Parser:call_arguments()
    local token = self:peek()
    if token and token.type == "STRING" then
        self:advance()
        return { { type = ASTNode.LITERAL, value = token.value, line = token.line } }
    elseif self:check("{") then
        return { self:table_constructor() }
    end
    self:expect("(")
    local args = {}
    if not self:check(")") then
        args = self:expression_list()
    end
    self:expect(")")
    return args
end

function Parser:suffixed_expression()
    local expr = self:primary_expression()
    while true do
        local token = self:peek()
        if not token then break end
        local line = token.line
        if self:accept(".") then
            local name = self:name()
            expr = { type = ASTNode.MEMBER_EXPRESSION, object = expr,
                     property = { type = ASTNode.LITERAL, value = name, line = line }, line = line }
        elseif self:accept("[") then
            local key = self:expression()
            self:expect("]")
            expr = { type = ASTNode.MEMBER_EXPRESSION, object = expr, property = key, line = line }
        elseif self:accept(":") then
            local method = self:name()
            expr = { type = ASTNode.METHOD_CALL, object = expr, method = method,
                     arguments = self:call_arguments(), line = line }
        elseif self:check("(") or self:check("{") or token.type == "STRING" then
            expr = { type = ASTNode.FUNCTION_CALL, callee = expr,
                     arguments = self:call_arguments(), line = line }
        else
            break
        end
    end
    return expr
end

function Parser:table_constructor()
    local line = self:line()
    self:expect("{")
    local items = {}

    while not self:check("}") do
        local token, next_token = self:peek(), self:peek(1)
        if token.type == "IDENTIFIER" and next_token and next_token.value == "="
            and next_token.type == "OPERATOR" then
            self:advance()
            self:advance()
            table.insert(items, {
                key = { type = ASTNode.LITERAL, value = token.value, line = token.line },
                value = self:expression()
            })
        elseif self:accept("[") then
            local key = self:expression()
            self:expect("]")
            self:expect("=")
            table.insert(items, { key = key, value = self:expression() })
        else
            table.insert(items, { value = self:expression() })
        end

        if not (self:accept(",") or self:accept(";")) then
            break
        end
    end

    self:expect_match("}", "{", line)
    return { type = ASTNode.TABLE_LITERAL, items = items, line = line }
end

return Parser
