local registrationLocks = {}

local RESOURCE_NAME = GetCurrentResourceName()

local function log(message)
    print(('[%s] %s'):format(RESOURCE_NAME, message))
end


-- Database layer notes (oxmysql):
-- * Use positional "?" placeholders with an array of parameters. The
--   "@name" syntax is mysql-async syntax; oxmysql silently drops "@name"
--   parameters (named-placeholders only understands ":name"), so every
--   "@param" query matched nothing / wrote NULLs.
-- * oxmysql does NOT call the callback at all when a query fails, unless
--   callback errors are enabled (see "mysql_option 'return_callback_errors'"
--   in fxmanifest.lua). The timeout below turns that silent hang into a
--   proper failure instead of leaving the player stuck forever.
local DB_TIMEOUT_MS = 8000

local function dbCall(kind, query, params, callback, convert)
    params = params or {}
    callback = callback or function() end

    local function failureResult()
        if kind == 'query' then return {} end
        if kind == 'update' then return 0 end
        return nil
    end

    local finished = false
    local function finish(result, success)
        if finished then return end
        finished = true
        callback(result, success)
    end

    local function fail(message)
        log(message)
        finish(failureResult(), false)
    end

    SetTimeout(DB_TIMEOUT_MS, function()
        if finished then return end
        fail(('Database %s timed out after %dms (the MySQL adapter never called back; look for the oxmysql error above it). Query: %s'):format(
            kind, DB_TIMEOUT_MS, query
        ))
    end)

    local function onResult(result, queryError)
        if queryError then
            fail(('Database %s failed: %s | Query: %s'):format(kind, tostring(queryError), query))
            return
        end

        local value, success = convert(result)
        finish(value, success)
    end

    local ok, callError = pcall(function()
        if kind == 'query' and MySQL and MySQL.query then
            MySQL.query(query, params, onResult)
        elseif kind == 'update' and MySQL and MySQL.update then
            MySQL.update(query, params, onResult)
        elseif kind == 'insert' and MySQL and MySQL.insert then
            MySQL.insert(query, params, onResult)
        elseif kind == 'query' and MySQL and MySQL.Async and MySQL.Async.fetchAll then
            MySQL.Async.fetchAll(query, params, onResult)
        elseif kind == 'update' and MySQL and MySQL.Async and MySQL.Async.execute then
            MySQL.Async.execute(query, params, onResult)
        elseif kind == 'insert' and MySQL and MySQL.Async and MySQL.Async.insert then
            MySQL.Async.insert(query, params, onResult)
        elseif GetResourceState('oxmysql') == 'started' then
            -- Call the export the same way oxmysql's own MySQL.lua does and
            -- pass isPromise=true so SQL errors are reported to the callback
            -- instead of only being logged (and swallowed) by oxmysql.
            local oxmysql = exports.oxmysql
            oxmysql[kind](nil, query, params, onResult, RESOURCE_NAME, true)
        else
            fail('No supported MySQL adapter was found (MySQL global missing and oxmysql is not started). Make sure oxmysql is ensured before this resource.')
        end
    end)

    if not ok then
        fail(('Database %s failed to start: %s'):format(kind, tostring(callError)))
    end
end

local function dbQuery(query, params, callback)
    dbCall('query', query, params, callback, function(result)
        return type(result) == 'table' and result or {}, true
    end)
end

local function dbUpdate(query, params, callback)
    dbCall('update', query, params, callback, function(affectedRows)
        return tonumber(affectedRows) or 0, true
    end)
end

local function dbInsert(query, params, callback)
    dbCall('insert', query, params, callback, function(insertId)
        return tonumber(insertId), insertId ~= nil and insertId ~= false
    end)
end

local function trim(value)
    if value == nil then return '' end
    return tostring(value):match('^%s*(.-)%s*$') or ''
end

local function utf8Truncate(value, maximumCharacters)
    value = tostring(value or '')

    if utf8 and utf8.offset then
        local ok, byteOffset = pcall(utf8.offset, value, maximumCharacters + 1)
        if ok and byteOffset then return value:sub(1, byteOffset - 1) end
    end

    return value:sub(1, maximumCharacters * 4)
end

local function sanitizeName(value)
    value = trim(value)
    value = value:gsub('[%c]', ''):gsub('~[%w_]+~', ''):gsub('%^%d', '')
    value = value:gsub('%s+', ' ')
    return trim(utf8Truncate(value, 24))
end

local function getIdentifier(xPlayer)
    if xPlayer then
        if type(xPlayer.getIdentifier) == 'function' then
            local ok, identifier = pcall(xPlayer.getIdentifier)
            if ok and trim(identifier) ~= '' then return trim(identifier) end
        end

        if trim(xPlayer.identifier) ~= '' then return trim(xPlayer.identifier) end
    end

    return nil
end

local function getIdentifierForSource(source)
    local identifiers = GetPlayerIdentifiers(source)
    for _, prefix in ipairs({ 'license:', 'license2:', 'steam:', 'fivem:' }) do
        for _, identifier in ipairs(identifiers) do
            if identifier:sub(1, #prefix) == prefix then return identifier end
        end
    end
    return identifiers[1]
end

local function addIdentifier(candidates, seen, identifier)
    identifier = trim(identifier)
    if identifier == '' then return end

    local current = identifier
    for _ = 1, 3 do
        if not seen[current] then
            seen[current] = true
            candidates[#candidates + 1] = current
        end

        local stripped = current:gsub('^[^:]+:', '')
        if stripped == current then break end
        current = stripped
    end
end

local function getIdentifierCandidates(source, xPlayer)
    local candidates, seen = {}, {}
    addIdentifier(candidates, seen, getIdentifier(xPlayer))

    if xPlayer and type(xPlayer.get) == 'function' then
        local ok, identifier = pcall(xPlayer.get, 'identifier')
        if ok then addIdentifier(candidates, seen, identifier) end
    end

    for _, identifier in ipairs(GetPlayerIdentifiers(source)) do
        addIdentifier(candidates, seen, identifier)
    end

    return candidates
end

local function isIdentityComplete(user)
    if type(user) ~= 'table' then return false end

    local height = tonumber(user.height)
    return trim(user.firstname) ~= ''
        and trim(user.lastname) ~= ''
        and trim(user.dateofbirth) ~= ''
        and trim(user.sex) ~= ''
        and height ~= nil
        and height > 0
end

local function hasValidSkin(skinField)
    if skinField == nil then return false end
    if type(skinField) == 'table' then return next(skinField) ~= nil end
    if type(skinField) ~= 'string' then return false end

    local compact = skinField:gsub('%s', '')
    if compact == '' or compact == 'null' or compact == 'NULL' or compact == '{}' or compact == '[]' then
        return false
    end

    local ok, decoded = pcall(json.decode, skinField)
    return ok and type(decoded) == 'table' and next(decoded) ~= nil
end

local function userScore(user)
    local score = 0
    if isIdentityComplete(user) then score = score + 100 end
    if hasValidSkin(user.skin) then score = score + 50 end
    if trim(user.accounts) ~= '' and trim(user.accounts) ~= '{}' then score = score + 20 end
    if trim(user.inventory) ~= '' and trim(user.inventory) ~= '{}' then score = score + 10 end
    if trim(user.job) ~= '' and user.job ~= 'unemployed' then score = score + 5 end
    score = score + ((tonumber(user.id) or 0) / 1000000)
    return score
end

local function chooseBestUser(rows)
    if type(rows) ~= 'table' or #rows == 0 then return nil, false end

    local best = rows[1]
    local anySkin = hasValidSkin(best.skin)

    for index = 2, #rows do
        local row = rows[index]
        if userScore(row) > userScore(best) then best = row end
        if hasValidSkin(row.skin) then anySkin = true end
    end

    if #rows > 1 then
        log(('WARNING: %d users rows share identifier %s. No row was deleted automatically; selected id=%s for identity checks.'):format(
            #rows,
            tostring(best.identifier),
            tostring(best.id)
        ))
    end

    return best, anySkin
end

local function fetchUserRows(source, xPlayer, callback)
    local candidates = getIdentifierCandidates(source, xPlayer)
    local index = 1
    local ambiguousSuffix = false

    local function trySuffix(suffixIndex)
        local candidate = candidates[suffixIndex]
        if not candidate then
            -- All queries succeeded but no existing row was found. That is
            -- NOT a database failure: a brand-new player has no row yet and
            -- must be allowed to register (the INSERT path in
            -- esx_identity_custom:registerIdentity). Only an ambiguous
            -- suffix match is reported as a failure here, so we never
            -- attach a new identity to the wrong character.
            callback({}, getIdentifier(xPlayer), not ambiguousSuffix)
            return
        end

        if #candidate < 15 then
            trySuffix(suffixIndex + 1)
            return
        end

        dbQuery(
            'SELECT * FROM users WHERE identifier LIKE ? ORDER BY id DESC',
            { '%' .. candidate },
            function(rows, success)
                if not success then
                    callback({}, getIdentifier(xPlayer), false)
                    return
                end

                if #rows > 0 then
                    local identifiers = {}
                    for _, row in ipairs(rows) do identifiers[tostring(row.identifier)] = true end
                    local distinct = 0
                    for _ in pairs(identifiers) do distinct = distinct + 1 end

                    if distinct == 1 then
                        callback(rows, tostring(rows[1].identifier), true)
                        return
                    end

                    ambiguousSuffix = true
                    log(('Ambiguous suffix match for source %s and candidate %s; refusing to select the wrong character.'):format(
                        tostring(source), candidate
                    ))
                end

                trySuffix(suffixIndex + 1)
            end
        )
    end

    local function tryExact()
        local candidate = candidates[index]
        if not candidate then
            trySuffix(1)
            return
        end
        index = index + 1

        dbQuery(
            'SELECT * FROM users WHERE identifier = ? ORDER BY id DESC',
            { candidate },
            function(rows, success)
                if not success then
                    callback({}, getIdentifier(xPlayer), false)
                    return
                end

                if #rows > 0 then
                    callback(rows, tostring(rows[1].identifier), true)
                    return
                end

                tryExact()
            end
        )
    end

    tryExact()
end

local function getAccountMoney(xPlayer, accountName)
    if not xPlayer then return 0 end

    if type(xPlayer.getAccount) == 'function' then
        local ok, account = pcall(xPlayer.getAccount, accountName)
        if ok and type(account) == 'table' then
            return math.floor(tonumber(account.money or account.amount) or 0)
        end
    end

    if accountName == 'money' and type(xPlayer.getMoney) == 'function' then
        local ok, money = pcall(xPlayer.getMoney)
        if ok then return math.floor(tonumber(money) or 0) end
    end

    return 0
end

local function getGroup(xPlayer)
    if not xPlayer then return 'user' end

    if type(xPlayer.getGroup) == 'function' then
        local ok, group = pcall(xPlayer.getGroup)
        if ok and trim(group) ~= '' then return trim(group) end
    end

    return trim(xPlayer.group) ~= '' and trim(xPlayer.group) or 'user'
end

local function syncXPlayerIdentity(source, xPlayer, user, notifyRegistration)
    if not isIdentityComplete(user) then return false end

    local firstname = sanitizeName(user.firstname)
    local lastname = sanitizeName(user.lastname)
    local fullName = trim(('%s %s'):format(firstname, lastname))
    local dateofbirth = trim(user.dateofbirth)
    local sex = tostring(user.sex):lower() == 'f' and 'f' or 'm'
    local height = tonumber(user.height)
    local phone = trim(user.phone_number)

    if xPlayer then
        if type(xPlayer.setName) == 'function' then pcall(xPlayer.setName, fullName) end
        if type(xPlayer.set) == 'function' then
            pcall(xPlayer.set, 'firstName', firstname)
            pcall(xPlayer.set, 'lastName', lastname)
            pcall(xPlayer.set, 'firstname', firstname)
            pcall(xPlayer.set, 'lastname', lastname)
            pcall(xPlayer.set, 'dateofbirth', dateofbirth)
            pcall(xPlayer.set, 'sex', sex)
            pcall(xPlayer.set, 'height', height)
            pcall(xPlayer.set, 'phone_number', phone)
        end
    end


    local profile = {
        fullName = fullName,
        firstName = firstname,
        lastName = lastname,
        firstname = firstname,
        lastname = lastname,
        name = fullName,
        dateofbirth = dateofbirth,
        sex = sex,
        height = height,
        phone_number = phone,
        cash = getAccountMoney(xPlayer, 'money'),
        bank = getAccountMoney(xPlayer, 'bank'),
        group = getGroup(xPlayer),
        fromDatabase = true,
        fromIdentity = true
    }

    local playerState = Player(source)
    if playerState and playerState.state then
        playerState.state:set('firstName', firstname, true)
        playerState.state:set('lastName', lastname, true)
        playerState.state:set('firstname', firstname, true)
        playerState.state:set('lastname', lastname, true)
        playerState.state:set('name', fullName, true)
        playerState.state:set('identity', profile, true)
    end

    TriggerClientEvent('vn-hud:client:setProfile', source, profile)
    TriggerClientEvent('vn-hud:client:setIdentity', source, profile)
    TriggerClientEvent('esx_identity_custom:identityUpdated', source, profile)
    TriggerEvent('esx_identity_custom:server:identityUpdated', source, xPlayer, profile)

    if notifyRegistration then
        TriggerClientEvent('esx_identity_custom:registrationComplete', source, profile)
    end

    return true
end

local function isDateOfBirthValid(dob)
    local year, month, day = tostring(dob or ''):match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$')
    year, month, day = tonumber(year), tonumber(month), tonumber(day)
    if not year or not month or not day then return false end

    local currentYear = tonumber(os.date('%Y')) or 2026
    if year < 1900 or year > currentYear or month < 1 or month > 12 then return false end

    local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    local leapYear = (year % 4 == 0 and year % 100 ~= 0) or (year % 400 == 0)
    if leapYear then days[2] = 29 end

    return day >= 1 and day <= days[month]
end

local function sendError(source, message)
    TriggerClientEvent('esx_identity_custom:registrationError', source, message)
end

RegisterNetEvent('esx_identity_custom:checkIdentity', function(requestId)
    local playerId = source
    fetchUserRows(playerId, nil, function(rows, matchedIdentifier, success)
        if not success then
            TriggerClientEvent('esx_identity_custom:checkIdentityResult', playerId, requestId, { registered = false, hasSkin = false })
            return
        end

        local user, anySkin = chooseBestUser(rows)
        local registered = isIdentityComplete(user)
        if registered then syncXPlayerIdentity(playerId, nil, user, false) end

        TriggerClientEvent('esx_identity_custom:checkIdentityResult', playerId, requestId, {
            registered = registered,
            hasSkin = anySkin,
            firstname = user and user.firstname or nil,
            lastname = user and user.lastname or nil,
            fullName = user and trim(('%s %s'):format(user.firstname or '', user.lastname or '')) or nil,
            dateofbirth = user and user.dateofbirth or nil,
            sex = user and user.sex or nil,
            height = user and user.height or nil,
            phone_number = user and user.phone_number or nil,
            lastPosition = user and tonumber(user.last_x) and tonumber(user.last_y) and tonumber(user.last_z) and {
                x = tonumber(user.last_x),
                y = tonumber(user.last_y),
                z = tonumber(user.last_z),
                heading = tonumber(user.last_heading) or 0.0
            } or nil,
            identifier = matchedIdentifier
        })
    end)
end)

RegisterNetEvent('esx_identity_custom:registerIdentity', function(data)
    local source = source
    if source <= 0 or registrationLocks[source] or type(data) ~= 'table' then return end

    local xPlayer = nil

    local firstname = sanitizeName(data.firstname or data.firstName)
    local lastname = sanitizeName(data.lastname or data.lastName)
    local dateofbirth = trim(data.dateofbirth or data.dateOfBirth)
    local sex = tostring(data.sex or data.gender or ''):lower() == 'f' and 'f' or 'm'
    local height = tonumber(data.height)
    local phone = tostring(data.phone or data.phone_number or ''):gsub('%D', ''):sub(1, 20)

    if firstname == '' or lastname == '' then
        sendError(source, 'Please enter your first and last name.')
        return
    end
    if not isDateOfBirthValid(dateofbirth) then
        sendError(source, 'Please select a valid date of birth.')
        return
    end
    if not height or height < 50 or height > 250 then
        sendError(source, 'Please enter a valid height (50-250 cm).')
        return
    end
    if phone == '' or #phone < 6 then
        sendError(source, 'Please enter a valid phone number.')
        return
    end

    registrationLocks[source] = true

    fetchUserRows(source, xPlayer, function(rows, matchedIdentifier, querySuccess)
        if not querySuccess then
            registrationLocks[source] = nil
            sendError(source, 'Database lookup failed. Please try again.')
            return
        end

        local identityData = {
            firstname = firstname,
            lastname = lastname,
            dateofbirth = dateofbirth,
            sex = sex,
            height = height,
            phone_number = phone
        }

        local function finishRegistration()
            registrationLocks[source] = nil
            syncXPlayerIdentity(source, xPlayer, identityData, true)
            log(('Identity registered: %s | %s %s'):format(matchedIdentifier or getIdentifier(xPlayer) or 'unknown', firstname, lastname))
        end

        if #rows > 0 and matchedIdentifier then
            if #rows > 1 then
                log(('WARNING: updating identity fields on %d duplicate rows for %s; no row will be deleted automatically.'):format(
                    #rows, matchedIdentifier
                ))
            end

            dbUpdate(
                [[
                    UPDATE users SET
                        firstname = ?,
                        lastname = ?,
                        dateofbirth = ?,
                        sex = ?,
                        height = ?,
                        phone_number = ?
                    WHERE identifier = ?
                ]],
                { firstname, lastname, dateofbirth, sex, height, phone, matchedIdentifier },
                function(_, updateSuccess)
                    if not updateSuccess then
                        registrationLocks[source] = nil
                        sendError(source, 'Identity update failed. Please try again.')
                        return
                    end

                    finishRegistration()
                end
            )
            return
        end

        local identifier = getIdentifierForSource(source)
        if not identifier then
            registrationLocks[source] = nil
            sendError(source, 'No valid player identifier was found.')
            return
        end

        dbInsert(
            [[
                INSERT INTO users
                    (identifier, firstname, lastname, dateofbirth, sex, height, phone_number)
                VALUES
                    (?, ?, ?, ?, ?, ?, ?)
            ]],
            { identifier, firstname, lastname, dateofbirth, sex, height, phone },
            function(_, insertSuccess)
                if not insertSuccess then
                    registrationLocks[source] = nil
                    sendError(source, 'Identity insert failed. Please try again.')
                    return
                end

                matchedIdentifier = identifier
                finishRegistration()
            end
        )
    end)
end)

local function persistPlayerPosition(playerId)
    local ped = GetPlayerPed(playerId)
    if not ped or ped == 0 then return end

    local coords = GetEntityCoords(ped)
    local heading = GetEntityHeading(ped)
    fetchUserRows(playerId, nil, function(_, identifier, success)
        if not success or not identifier then return end
        dbUpdate(
            'UPDATE users SET last_x = ?, last_y = ?, last_z = ?, last_heading = ? WHERE identifier = ?',
            { coords.x, coords.y, coords.z, heading, identifier },
            function() end
        )
    end)
end

RegisterNetEvent('vn_identity_custom:savePosition', function()
    local playerId = source
    persistPlayerPosition(playerId)
end)

AddEventHandler('playerDropped', function()
    registrationLocks[source] = nil
    persistPlayerPosition(source)
end)
