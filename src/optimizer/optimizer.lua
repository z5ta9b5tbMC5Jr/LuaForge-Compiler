-- Optimizer module for LuaForge
-- Applies various optimizations to the AST

local Optimizer = {}

function Optimizer.new()
    local optimizer = {}
    setmetatable(optimizer, {__index = Optimizer})
    return optimizer
end

-- Helper function to check if a node is a literal
function Optimizer:is_literal(node)
    return node and node.type == "Literal"
end

-- Helper function to get literal value
function Optimizer:get_literal_value(node)
    if self:is_literal(node) then
        return node.value
    end
    return nil
end

-- Constant folding optimization
function Optimizer:constant_folding(ast)
    return self:traverse_and_transform(ast, function(node)
        if node.type == "BinaryExpression" then
            local left_val = self:get_literal_value(node.left)
            local right_val = self:get_literal_value(node.right)

            local op = node.operator
            local lt, rt = type(left_val), type(right_val)
            local numeric = lt == "number" and rt == "number"
            local foldable
            if op == "and" or op == "or" or op == "==" or op == "~=" then
                foldable = left_val ~= nil and right_val ~= nil
            elseif op == ".." then
                foldable = (lt == "string" or lt == "number") and (rt == "string" or rt == "number")
            elseif op == "<" or op == ">" or op == "<=" or op == ">=" then
                foldable = numeric or (lt == "string" and rt == "string")
            else
                foldable = numeric
            end

            if foldable then
                local result = nil

                if op == "+" then
                    result = left_val + right_val
                elseif op == "-" then
                    result = left_val - right_val
                elseif op == "*" then
                    result = left_val * right_val
                elseif op == "/" then
                    if right_val ~= 0 then
                        result = left_val / right_val
                    end
                elseif op == "%" then
                    -- integer % 0 is a runtime error: leave it to the VM
                    if right_val ~= 0 then
                        result = left_val % right_val
                    end
                elseif op == "//" then
                    if right_val ~= 0 then
                        result = left_val // right_val
                    end
                elseif op == "^" then
                    result = left_val ^ right_val
                elseif op == ".." then
                    result = tostring(left_val) .. tostring(right_val)
                elseif op == "==" then
                    result = left_val == right_val
                elseif op == "~=" then
                    result = left_val ~= right_val
                elseif op == "<" then
                    result = left_val < right_val
                elseif op == ">" then
                    result = left_val > right_val
                elseif op == "<=" then
                    result = left_val <= right_val
                elseif op == ">=" then
                    result = left_val >= right_val
                elseif op == "and" then
                    result = left_val and right_val
                elseif op == "or" then
                    result = left_val or right_val
                end

                if result ~= nil then
                    return {
                        type = "Literal",
                        value = result,
                        raw = tostring(result)
                    }
                end
            end
        elseif node.type == "UnaryExpression" then
            local operand_val = self:get_literal_value(node.operand)

            if operand_val ~= nil then
                local result = nil
                local op = node.operator

                if op == "-" then
                    if type(operand_val) == "number" then result = -operand_val end
                elseif op == "not" then
                    result = not operand_val
                end

                if result ~= nil then
                    return {
                        type = "Literal",
                        value = result,
                        raw = tostring(result)
                    }
                end
            end
        end

        return node
    end)
end

-- Dead code elimination
function Optimizer:dead_code_elimination(ast)
    return self:traverse_and_transform(ast, function(node)
        if node.type == "IfStatement" then
            local condition_val = self:get_literal_value(node.condition)
            local is_nil = self:is_literal(node.condition) and node.condition.value == nil

            if condition_val ~= nil or is_nil then
                -- Keep the branch inside a 'do' block so its locals stay scoped
                local body
                if condition_val then
                    body = node.consequent
                else
                    body = node.alternate or {}
                end
                if #body == 0 then
                    return { type = "Program", body = {} }
                end
                return { type = "DoStatement", body = body, line = node.line }
            end
        elseif node.type == "WhileStatement" then
            local condition_val = self:get_literal_value(node.condition)

            if condition_val ~= nil and not condition_val then
                -- While condition is always false, remove the loop
                return {
                    type = "Program",
                    body = {}
                }
            end
        end

        return node
    end)
end

-- Wraps multi-value expressions so that replacing "false or f()" by "f()"
-- still yields exactly one value
local function single_value(node)
    if node.type == "FunctionCall" or node.type == "MethodCall" or node.type == "Vararg" then
        return { type = "Paren", expression = node, line = node.line }
    end
    return node
end

-- Peephole optimization
function Optimizer:peephole_optimization(ast)
    return self:traverse_and_transform(ast, function(node)
        -- Optimize boolean expressions
        if node.type == "BinaryExpression" then
            if node.operator == "and" then
                local left_val = self:get_literal_value(node.left)
                local right_val = self:get_literal_value(node.right)

                -- false and X -> false
                if left_val == false then
                    return {
                        type = "Literal",
                        value = false,
                        raw = "false"
                    }
                end

                -- true and X -> X
                if left_val == true then
                    return single_value(node.right)
                end

            elseif node.operator == "or" then
                local left_val = self:get_literal_value(node.left)
                local right_val = self:get_literal_value(node.right)

                -- true or X -> true
                if left_val == true then
                    return {
                        type = "Literal",
                        value = true,
                        raw = "true"
                    }
                end

                -- false or X -> X
                if left_val == false then
                    return single_value(node.right)
                end

            end

            -- Note: identities such as "x + 0 -> x" or "x * 0 -> 0" are not applied,
            -- because they change the result for strings ("5" + 0 == 5), floats
            -- (inf * 0 is nan) or drop side effects of function calls.
        end

        return node
    end)
end

-- Generic tree traversal and transformation
function Optimizer:traverse_and_transform(node, transform_func)
    if not node then return nil end

    -- First, recursively transform children
    local new_node = {}
    for key, value in pairs(node) do
        if type(value) == "table" then
            if value.type then
                -- Single AST node
                new_node[key] = self:traverse_and_transform(value, transform_func)
            elseif type(value) == "table" and #value > 0 then
                -- Array of nodes
                new_node[key] = {}
                for i, child in ipairs(value) do
                    -- Arrays of plain values (e.g. parameter names) are copied as-is
                    local transformed = child
                    if type(child) == "table" then
                        transformed = self:traverse_and_transform(child, transform_func)
                    end
                    if transformed then
                        if transformed.type == "Program" and transformed.body then
                            -- Flatten program nodes
                            for _, stmt in ipairs(transformed.body) do
                                table.insert(new_node[key], stmt)
                            end
                        else
                            table.insert(new_node[key], transformed)
                        end
                    end
                end
            else
                new_node[key] = value
            end
        else
            new_node[key] = value
        end
    end

    -- Then apply transformation to this node
    return transform_func(new_node)
end

return Optimizer