--[[--
- read the `stalwart-cli apply` .ndjson plan (arg #1) and stalwart json schema (path in arg #3)
- recursively walk through all entries in the `stalwart-cli apply` plan and
	- note down definitions of and references to IDs, resolving them when possible, building a dependency graph
	- report any type errors
	- report any ID references without a corresponding definition
- if checking was successful, do a topological sort of the entries, ensuring definitions come before references
- write to the output file (path in arg #2)
--]]--

-- startup
local input, output_path, schema_path, should_reload = ...
assert(input and output_path and schema_path, "missing args")
should_reload = should_reload == "--reload"

local json = require("dkjson")
local json_object_mt = { __jsontype = "object" }

-- friendly name for a given type
local function nameof(ty)
	if type(ty) == "string" then return ty
	elseif ty == nil then return "(nil type)"
	elseif ty == false then return "(server set)"
	elseif ty.kind == "nullable" then return nameof(ty.of) .. "?"
	elseif ty.kind == "prim" then
		local data = ty.data or {}
		local fmt, min, max = data.format, data.min, data.max
		if fmt or min or max then
			local segments = { ty.ty, "<" }
			if fmt then table.insert(segments, fmt) end
			if min or max then
				if fmt then table.insert(segments, " ") end
				if min then table.insert(segments, tostring(min)) end
				table.insert(segments, "..")
				if max then
					table.insert(segments, "=")
					table.insert(segments, tostring(max))
				end
			end
			table.insert(segments, ">")
			return table.concat(segments)
		else return ty.ty end
	elseif ty.kind == "ref" then return "id<" .. nameof(ty.of) .. ">"
	elseif ty.kind == "list" then return "list<" .. nameof(ty.of) .. ">"
	elseif ty.kind == "set" then return "set<" .. nameof(ty.of) .. ">"
	elseif ty.kind == "map" then return "map<" .. nameof(ty.key) .. "," .. nameof(ty.val) .. ">"
	elseif ty.kind == "obj" or ty.kind == "var" then return ty.name
	elseif ty.kind == "enum" then return "enum<" .. ty.name .. ">"
	end
	return "(unknown type)"
end

-- `type` specialized for json, since json.decode always sets metatables for tables so __jsontype is `array` or `object`
local function jty(val)
	if val == json.null then return "null" end
	local meta = getmetatable(val)
	return meta and meta.__jsontype or type(val)
end

-- object types are referred to as `x:name` in some places of the schema and as `name` in
-- others, normalize on the latter so both spellings map onto the same behavior/dependency
local function dex(name)
	if type(name) ~= "string" then return name end
	if name:sub(1, 2) == "x:" then return name:sub(3) else return name end
end

local schema
do
	local fi = assert(io.open(schema_path), "failed to open schema file")
	schema = json.decode((assert(fi:read("*a"), "failed to read schema file")))
	assert(io.close(fi), "failed to close schema file")
end

-- `schema.schemas` is keyed by whatever spelling the referrer used, so try every spelling
local function schema_of(name)
	if type(name) ~= "string" then return nil end
	return schema.schemas[name] or schema.schemas[dex(name)] or schema.schemas["x:" .. dex(name)]
end

-- take the schema and convert it into a more understandable form
local behaviors = {}
do
	local function nullable(of) return { kind = "nullable", of = of } end
	local function prim(ty, data) return { kind = "prim", ty = ty, data = data } end
	local function ref(of) return { kind = "ref", of = of } end
	local function list(of, min) return { kind = "list", of = of, min = min } end
	local function set(of, min) return { kind = "set", of = of, min = min } end
	local function map(key, val) return { kind = "map", key = key, val = val } end
	local function obj(name, fields) return { kind = "obj", name = name, fields = fields } end
	local function var(name, variants) return { kind = "var", name = name, variants = variants } end
	local function enum(name, variants) return { kind = "enum", name = name, variants = variants } end

	local walk_schema

	local function walk_ty(ty)
		if not ty then return nil end
		local out
		if ty.type == "boolean" or ty.type == "number" or ty.type == "string" then out = prim(ty.type, ty)
		elseif ty.type == "utcDateTime" then out = prim("datetime")
		elseif ty.type == "blobId" then out = prim("blob")
		elseif ty.type == "objectId" then out = ref(dex(ty.objectName))
		elseif ty.type == "object" then
			walk_schema(ty.objectName)
			out = dex(ty.objectName)
		elseif ty.type == "objectList" then
			walk_schema(ty.objectName)
			out = list(dex(ty.objectName))
		elseif ty.type == "map" then out = map(walk_ty(ty.keyClass), walk_ty(ty.valueClass))
		elseif ty.type == "set" then out = set(walk_ty(ty.class))
		elseif ty.type == "enum" then
			local variants = {}
			for _, info in ipairs(schema.enums[ty.enumName] or {}) do variants[info.name] = true end
			out = enum(dex(ty.enumName), variants)
		end
		if out and ty.nullable then return nullable(out) end
		return out
	end

	-- the behavior is registered *before* its fields are walked, so recursive schemas
	-- terminate and resolve to the very same (later completed) object
	function walk_schema(name)
		local key = dex(name)
		local cached = behaviors[key]
		if cached then return cached end

		local sch = schema_of(name)
		if not sch then return nil end

		if sch.type == "single" then
			local res = obj(key, {})
			behaviors[key] = res
			behaviors[name] = res
			for fname, prop in pairs((schema.fields[sch.schemaName] or {}).properties or {}) do
				if prop.update == "serverSet" then res.fields[fname] = false
				else res.fields[fname] = walk_ty(prop.type) or false end
			end
			return res
		elseif sch.type == "multiple" then
			local res = var(key, {})
			behaviors[key] = res
			behaviors[name] = res
			for _, variant in ipairs(sch.variants or {}) do
				local data
				if variant.schemaName then data = walk_schema(variant.schemaName) end
				if not data then
					data = obj(dex(variant.schemaName or variant.name), {})
				elseif data.kind == "obj" then
					-- copy the fields, so the discriminant does not leak into the shared
					-- behavior of the variant's schema type
					local fields = {}
					for fname, fty in pairs(data.fields) do fields[fname] = fty end
					data = obj(data.name, fields)
				end
				if data.kind == "obj" then data.fields["@type"] = prim("string", "discriminant") end
				res.variants[variant.name] = data
			end
			return res
		end

		return nil
	end

	-- populate `behaviors` for every type a plan operation can name. this is *required*
	-- regardless of the dependency graph below: `walk_schema` is the only producer of the
	-- type information `recursearch` validates against.
	for name, info in pairs(schema.objects or {}) do
		if info.type == "object" or info.type == "singleton" then walk_schema(name) end
	end
end

-- build the type dependency graph: for every top level object type, the set of object
-- types that have to exist before an operation of that type can be applied
--
-- this can *not* be derived from the memoized `walk_schema` above: every schema is only
-- walked once, and inline (`object`/`objectList`) as well as multi-variant (`multiple`)
-- sub-schemas are walked as part of whichever type happens to be processed first.
-- collecting dependencies into a per-call table therefore silently dropped edges
-- depending on `pairs()` iteration order. e.g. `DnsServer -> Tenant` (via
-- `memberTenantId`) vanished whenever the `Hetzner` variant schema had already been
-- visited, which made the tenant reconcile after the objects referencing it.
local dependencies = {}
do
	-- direct `Id<...>` references and inline sub-schemas, by schema name
	local refs_memo, inline_memo = {}, {}

	local function scan_ty(ty, refs, inline)
		if not ty then return end
		local t = ty.type
		if t == "objectId" then refs[dex(ty.objectName)] = true
		elseif t == "object" or t == "objectList" then inline[ty.objectName] = true
		elseif t == "set" then scan_ty(ty.class, refs, inline)
		elseif t == "map" then
			scan_ty(ty.keyClass, refs, inline)
			scan_ty(ty.valueClass, refs, inline)
		end
	end

	-- memoized before recursing, so recursive schemas terminate
	local function scan_schema(name)
		local refs, inline = refs_memo[name], inline_memo[name]
		if refs then return refs, inline end
		refs, inline = {}, {}
		refs_memo[name], inline_memo[name] = refs, inline

		local sch = schema_of(name)
		if sch and sch.type == "single" then
			for _, prop in pairs((schema.fields[sch.schemaName] or {}).properties or {}) do
				if prop.update ~= "serverSet" then scan_ty(prop.type, refs, inline) end
			end
		elseif sch and sch.type == "multiple" then
			for _, variant in ipairs(sch.variants or {}) do
				if variant.schemaName then
					local vrefs, vinline = scan_schema(variant.schemaName)
					for r in pairs(vrefs) do refs[r] = true end
					for i in pairs(vinline) do inline[i] = true end
				end
			end
		end
		return refs, inline
	end

	local names = {}
	for name, info in pairs(schema.objects or {}) do
		if info.type == "object" or info.type == "singleton" then table.insert(names, name) end
	end
	table.sort(names) -- `pairs` order is undefined, the output should be reproducible

	for _, name in ipairs(names) do
		-- references of the type itself plus all references of sub-schemas embedded in it
		local deps, visited = {}, { [name] = true }
		local queue = { name }
		while #queue > 0 do
			local cur = table.remove(queue)
			local refs, inline = scan_schema(cur)
			for r in pairs(refs) do deps[dex(r)] = true end
			for i in pairs(inline) do
				if not visited[i] then
					visited[i] = true
					table.insert(queue, i)
				end
			end
		end
		deps[dex(name)] = nil -- a type is never its own prerequisite
		local list = {}
		for dep in pairs(deps) do table.insert(list, dep) end
		table.sort(list)
		dependencies[dex(name)] = list
	end
end

-- recursively search through all the objects and find references
local entries = {}
local instances = {}
do
	local issues = 0

	local defined = {}
	local awaiting_definition = {}

	-- ~fancy~ error printer
	local ansi_red, ansi_grey, ansi_reset = "\27[0m\27[1;31m", "\27[0m\27[2;37m", "\27[0m"
	local function err(parent, msg, ...)
		print(("%s[error]%s %s %s// %s%s"):format(ansi_red, ansi_reset, msg:format(...), ansi_grey, parent, ansi_reset))
		issues = issues + 1
	end

	-- helper to check for id referent type mismatches
	local function check_id_ty_match(parent, id, got, expected)
		local expected_variant
		do
			-- sometimes id referent types are like "Account/Group", which means they expect to get a group account, so we split that here
			local pos = expected:find("/")
			if pos then
				expected_variant = expected:sub(pos + 1)
				expected = expected:sub(1, pos - 1)
			end
		end

		if got.ty ~= expected or (expected_variant and got.variant ~= expected_variant) then
			err(
				parent,
				"id referent mismatch at `#%s`, expected `id<%s>`, got `id<%s>`",
				id,
				expected_variant and (expected .. "::" .. expected_variant) or expected,
				got.variant and (got.ty .. "::" .. got.variant) or got.ty
			)
		end
	end

	-- main recursive walker, doing typechecking and finding id dependencies
	local function recursearch(ty, val, parent)
		local beh = ty
		while type(beh) == "string" do beh = behaviors[beh] or behaviors[dex(beh)] end
		if beh == nil then return
		elseif beh == false then err(parent, "cannot modify server-set property")
		elseif beh.kind == "nullable" then
			if val == json.null then return end
			return recursearch(beh.of, val, parent)
		elseif beh.kind == "prim" then
			if beh.ty == "boolean" and type(val) ~= "boolean" then err(parent, "expected `%s` to be a boolean (got `%s`)", nameof(beh), jty(val))
			elseif beh.ty == "number" then
				if type(val) ~= "number" then err(parent, "expected `%s` to be a number (got `%s`)", nameof(beh), jty(val))
				else
					if beh.data.min and val < beh.data.min then err(parent, "expected to be at least `%f`", beh.data.min) end
					if beh.data.max and val > beh.data.max then err(parent, "expected to be at most `%f`", beh.data.max) end
				end
			elseif (beh.ty == "string" or beh.ty == "datetime" or beh.ty == "blob") and type(val) ~= "string" then err(parent, "expected `%s` to be a string (got `%s`)", nameof(beh), jty(val)) end
		elseif beh.kind == "ref" then
			if jty(val) ~= "string" then return err(parent, "expected `%s` to be a string (got `%s`)", nameof(beh), jty(val)) end
			if val:sub(1, 1) == "#" then val = val:sub(2)
			else err(parent, "missing `#` prefix for `Id<%s>`: `%s`", beh.of, val) end

			if defined[val] then
				local def = defined[val]
				check_id_ty_match(parent, val, def, beh.of)
			else
				local new = { ty = beh.of, parent = parent }
				if awaiting_definition[val] then table.insert(awaiting_definition[val], new)
				else awaiting_definition[val] = { new } end
			end
		elseif beh.kind == "list" then
			if jty(val) ~= "array" then return err(parent, "expected `%s` to be an array of `%s` (got `%s`)", nameof(beh), nameof(beh.of), jty(val)) end
			if beh.min and #val < beh.min then err(parent, "expected at least `%d` items", beh.min) end
			-- if we don't do this, empty tables are encoded as arrays, which aren't valid
			local new = setmetatable({}, json_object_mt)
			for i, elem in ipairs(val) do
				new[tostring(i - 1)] = recursearch(beh.of, elem, parent .. "[" .. i .. "]") or elem
			end
			return new
		elseif beh.kind == "set" then
			if jty(val) ~= "array" then return err(parent, "expected `%s` to be a unique array of `%s` (got `%s`)", nameof(beh), nameof(beh.of), jty(val)) end
			if beh.min and #val < beh.min then err(parent, "expected at least `%d` items", beh.min) end
			-- see above
			local new = setmetatable({}, json_object_mt)
			for i, elem in ipairs(val) do
				local current = parent .. "[" .. i .. "]"
				elem = recursearch(beh.of, elem, current) or elem
				if new[elem] then err(current, "duplicate set key `%s`", elem) end
				new[elem] = true
			end
			return new
		elseif beh.kind == "map" then
			if jty(val) ~= "object" then return err(parent, "expected `%s` to be an object mapping `%s` to `%s` (got `%s`)", nameof(beh), nameof(beh.key), nameof(beh.val), jty(val)) end
			for k, v in pairs(val) do
				recursearch(beh.key, k, parent .. "[key `" .. k .. "`]")
				val[k] = recursearch(beh.val, v, parent .. "[value for key `" .. k .. "`]") or v
			end
		elseif beh.kind == "obj" then
			if jty(val) ~= "object" then return err(parent, "expected object `%s` to be an object (got `%s`)", nameof(beh), jty(val)) end
			for k, v in pairs(val) do
				local vty = beh.fields[k]
				if vty == nil then err(parent, "`%s` has unknown key `%s`", nameof(beh), k)
				else val[k] = recursearch(vty, v, parent .. "." .. k) or v end
			end
		elseif beh.kind == "var" then
			if jty(val) ~= "object" then return err(parent, "expected multi-variant object `%s` to be an object (got `%s`)", nameof(beh), jty(val)) end
			local discriminant = val["@type"]
			if jty(discriminant) ~= "string" then return err(parent, "multi-variant object `%s` field `@type` must be a string (got `%s`)", nameof(beh), jty(discriminant)) end
			local vty = beh.variants[discriminant]
			if not vty then return err(parent, "multi-variant type `%s` does not have variant `%s`", nameof(beh), discriminant) end
			return recursearch(vty, val, ("(%s as %s::%s)"):format(parent, beh.name, discriminant))
		elseif beh.kind == "enum" then
			if jty(val) ~= "string" then return err(parent, "expected enum `%s` to be a string (got `%s`)", nameof(beh), type(val)) end
			if not beh.variants[val] then return err(parent, "enum `%s` does not have variant `%s`", nameof(beh), val) end
		else error("internal: unknown beh kind: " .. tostring(beh.kind)) end
	end

	-- go through each ndjson entry and start walking
	local ln = 0
	for line in input:gmatch("([^\n]+)") do
		ln = ln + 1
		local op = json.decode(line, 1, json.null)

		if jty(op) ~= "object" then err("<line " .. ln .. ">", "expected line to be an object (got `%s`)", jty(op))
		elseif jty(op["@type"]) ~= "string" then err("<line " .. ln .. ">", "expected `@type` field to be a string (got `%s`)", jty(op["@type"]))
		elseif jty(op.object) ~= "string" then err("<line " .. ln .. ">", "expected `object` field to be a string (got `%s`)", jty(op.object))
		elseif jty(op.value) ~= "object" then err("<operation: " .. op["@type"] .. " " .. op.object .. ">", "expected `value` field to be an object (got `%s`)", jty(op.value))
		elseif not (behaviors[op.object] or behaviors[dex(op.object)]) then err("<operation: " .. op["@type"] .. " " .. op.object .. ">", "unknown object type `%s`", op.object)
		else
			if op["@type"] == "update" then recursearch(op.object, op.value, "<" .. op.object .. ">")
			else
				local match_fields
				if jty(op.matchOn) == "array" then
					match_fields = op.matchOn
					for _, field in ipairs(match_fields) do
						-- quick and dirty way to trigger the condition
						if type(field) ~= "string" then match_fields = nil end
					end
				end
				if op.matchOn ~= nil and op.matchOn ~= json.null and op.matchOn ~= "*" and not match_fields then err("<operation: " .. op["@type"] .. " " .. op.object .. ">", "expected `matchOn` field to be null, \"*\", or an array of strings (got `%s`)", jty(op.matchOn)) end

				-- ignore empty object sets in upsert operations, so stalwart-cli doesn't complain about them
				if op["@type"] == "upsert" and not next(op.value) then goto continue end
				for id, val in pairs(op.value) do
					local parent = "<" .. op.object .. " #" .. id .. ">"
					if match_fields then
						for _, field in ipairs(match_fields) do
							if val[field] == nil then err(parent, "match field `%s` missing", field) end
						end
					end
					if defined[id] then err(parent, "duplicate id `%s` (other definition at <%s #%s>)", id, defined[id].op.object, id) end
					local entry = {
						op = op,

						ty = op.object,
						variant = val["@type"],
					}
					defined[id] = entry
					if awaiting_definition[id] then
						for _, waiter in ipairs(awaiting_definition[id]) do
							check_id_ty_match(waiter.parent, id, entry, waiter.ty)
						end
						awaiting_definition[id] = nil
					end
					recursearch(op.object, val, parent)
				end

				if op.scope ~= nil and op.scope ~= json.null then recursearch(op.object, op.scope, "<" .. op.object .. " scope>") end
			end
			local key = dex(op.object)
			table.insert(entries, op)
			if not instances[key] then instances[key] = {} end
			table.insert(instances[key], op)
		end
		::continue::
	end

	-- report any ids that went undefined
	for id, waiters in pairs(awaiting_definition) do
		for _, waiter in ipairs(waiters) do err(waiter.parent, "undefined id: %s", id) end
	end

	if issues > 0 then error(issues .. " issues were detected!") end
end

-- topo-sort the results, so dependencies come before their dependents
local result = {}
do
	local seen = {}

	local function visit(entry)
		if seen[entry] then return end
		seen[entry] = true

		for _, dep in ipairs(dependencies[dex(entry.object)] or {}) do
			for _, instance in ipairs(instances[dex(dep)] or {}) do visit(instance) end
		end

		table.insert(result, entry)
	end

	for _, entry in ipairs(entries) do visit(entry) end
end

if should_reload then
	table.insert(result, {
		["@type"] = "create",
		object = "Action",
		value = {
			reload = {
				["@type"] = "ReloadSettings",
			},
		},
	})
	print("plan will reload stalwart")
else print("plan will not reload stalwart") end

-- collect every seen field and then sort them so we produce a consistent field ordering every time
-- lua `pairs` returns keys in an implementation-defined (read: nondeterministic) order, so we're explicitly sorting them
local field_order = {}
do
	local field_order_seen = {}

	local function recurse_fields(val)
		if type(val) ~= "table" then return end
		if #val > 0 then
			for _, v in pairs(val) do recurse_fields(v) end
		else
			for k, v in pairs(val) do
				if not field_order_seen[k] then
					field_order_seen[k] = true
					table.insert(field_order, k)
				end
				recurse_fields(v)
			end
		end
	end

	for _, op in ipairs(result) do recurse_fields(op) end

	table.sort(field_order)
end

-- write output to file
local output = assert(io.open(output_path, "w"), "failed to open output file")
for _, op in ipairs(result) do
	assert(output:write(json.encode(op, { keyorder = field_order })), "failed to write output")
	assert(output:write("\n"), "failed to write output")
end
assert(output:close(), "failed to close output file")
