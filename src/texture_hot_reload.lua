local atlases = require("atlases")
local logging = require("logging")
local modHandler = require("mods")
local spriteLoader = require("sprite_loader")

local textureHotReload = {}

local MAX_FILES_PER_PASS = 256
local MAX_REFERENCE_ATTEMPTS = 3
local GAMEPLAY_ROOT = "Graphics/Atlases/Gameplay"

local state = nil

local function signatureOf(path)
    local info = love.filesystem.getInfo(path)

    if not info then
        return "missing"
    end

    return string.format("%s:%s", tostring(info.modtime or 0), tostring(info.size or 0))
end

local function modGameplayPrefix(modFolder)
    return string.format(modHandler.specificModContent, modFolder) .. "/" .. GAMEPLAY_ROOT .. "/"
end

local function collectModEntries(entries, modFolder, folder, useCache)
    local prefix = modGameplayPrefix(modFolder)
    local path = string.format(modHandler.specificModContent, modFolder) .. "/" .. (folder or GAMEPLAY_ROOT)
    local filenames = modHandler.getModFilenames(modFolder, path, nil, function(filename)
        return filename:sub(-4) == ".png"
    end, useCache ~= false)

    for _, filename in ipairs(filenames or {}) do
        local relative = filename:sub(#prefix + 1)

        if relative ~= "" then
            table.insert(entries, {
                path = filename,
                resource = relative:gsub("%.png$", "")
            })
        end
    end
end

local function collectReferencedEntries(entries, map)
    local seen = {}

    local function add(texture)
        if type(texture) ~= "string" or seen[texture] then
            return
        end

        seen[texture] = true

        local sprite = atlases.gameplay and rawget(atlases.gameplay, texture)

        if sprite and sprite.filename and not sprite.internalFile then
            table.insert(entries, {
                path = sprite.filename,
                resource = texture
            })
        end
    end

    for _, room in ipairs(map.rooms or {}) do
        for _, decal in ipairs(room.decalsFg or {}) do
            add(decal.texture)
        end

        for _, decal in ipairs(room.decalsBg or {}) do
            add(decal.texture)
        end
    end

    for _, style in ipairs(map.stylesFg or {}) do
        add(style.texture)
    end

    for _, style in ipairs(map.stylesBg or {}) do
        add(style.texture)
    end
end

local function addEntry(entries, signatures, entry)
    if signatures[entry.path] ~= nil then
        return false
    end

    signatures[entry.path] = signatureOf(entry.path)

    table.insert(entries, entry)

    return true
end

local function prepare(loadedState)
    if state and state.filename == loadedState.filename then
        return
    end

    local entries = {}
    local signatures = {}
    local modPath = modHandler.getFilenameModPath(loadedState.filename) or loadedState.filename
    local metadata = modHandler.getModMetadataFromPath(modPath)
    local modFolder = metadata and metadata._folderName

    for folder, info in pairs(modHandler.loadedMods) do
        local modEntries = {}

        if folder == modFolder then
            collectModEntries(modEntries, folder)

        elseif not info.zipFile then
            collectModEntries(modEntries, folder, GAMEPLAY_ROOT .. "/decals")
        end

        for _, entry in ipairs(modEntries) do
            addEntry(entries, signatures, entry)
        end
    end

    state = {
        filename = loadedState.filename,
        modFolder = modFolder,
        entries = entries,
        signatures = signatures,
        cursor = 1,
        total = #entries,
        referencedReady = false,
        referenceAttempts = 0
    }
end

local function refreshResource(resource)
    local atlas = atlases.gameplay
    local previous = rawget(atlas, resource)

    if previous and previous.loadedAt and not previous.internalFile then
        spriteLoader.removeExternalSprite(previous)
    end

    rawset(atlas, resource, nil)

    -- Resolve through the shared mount after updating its index: another mod may
    -- still provide the same name, or a removed override may reveal a vanilla sprite.
    if not atlases.getResource(resource, "Gameplay", atlas) then
        local vanilla = rawget(atlas, "__vanillaResources")

        rawset(atlas, resource, vanilla and vanilla[resource])
    end
end

local function discoverImageChanges()
    local resources = {}
    local removed = false

    for folder, info in pairs(modHandler.loadedMods) do
        -- Cached PNG lists are snapshots. Compare with the live folder mount to
        -- detect both added and removed files before refreshing the shared resources.
        if not info.zipFile then
            local entries = {}
            local present = {}
            local folderChanged = false
            local path = folder == state.modFolder and GAMEPLAY_ROOT or GAMEPLAY_ROOT .. "/decals"
            local prefix = string.format(modHandler.specificModContent, folder) .. "/" .. path .. "/"

            collectModEntries(entries, folder, path, false)

            for _, entry in ipairs(entries) do
                present[entry.path] = true

                if addEntry(state.entries, state.signatures, entry) then
                    folderChanged = true
                    resources[entry.resource] = true
                end
            end

            for index = #state.entries, 1, -1 do
                local entry = state.entries[index]

                if entry.path:sub(1, #prefix) == prefix and not present[entry.path] then
                    state.signatures[entry.path] = nil
                    table.remove(state.entries, index)
                    resources[entry.resource] = true
                    folderChanged = true
                    removed = true
                end
            end

            if folderChanged then
                modHandler.invalidateFilenamesCache(folder)
            end
        end
    end

    state.total = #state.entries

    if removed then
        state.cursor = 1
    end

    local decalsChanged = false

    for resource in pairs(resources) do
        refreshResource(resource)
        decalsChanged = decalsChanged or resource:sub(1, 7) == "decals/"
    end

    return next(resources) ~= nil, decalsChanged
end

local function refreshDecals()
    local tools = require("tools")
    local placement = tools.tools.placement

    if placement and (placement.layer == "decalsFg" or placement.layer == "decalsBg") then
        placement.refreshPlacements()

        if tools.currentTool == placement then
            local window = require("ui.windows").windowHandlers.tools

            if window then
                window.refreshMaterialList()
            end
        end
    end
end

local function ensureReferenced(loadedState)
    if not state or state.referencedReady or not loadedState.map then
        return
    end

    state.referenceAttempts = state.referenceAttempts + 1

    local entries = {}
    local added = 0

    collectReferencedEntries(entries, loadedState.map)

    for _, entry in ipairs(entries) do
        if addEntry(state.entries, state.signatures, entry) then
            added = added + 1
        end
    end

    state.total = #state.entries

    if added > 0 or state.referenceAttempts >= MAX_REFERENCE_ATTEMPTS then
        state.referencedReady = true
    end
end

local function checkImages()
    if not state or state.total == 0 then
        return false
    end

    local changed = false
    local checks = math.min(MAX_FILES_PER_PASS, state.total)

    for _ = 1, checks do
        local index = state.cursor
        local entry = state.entries[index]

        if entry then
            local signature = signatureOf(entry.path)

            if signature ~= state.signatures[entry.path] then
                state.signatures[entry.path] = signature

                if entry.resource and atlases.reloadResourceFromFile(entry.resource, entry.path, "Gameplay") then
                    changed = true
                end
            end
        end

        state.cursor = index % state.total + 1
    end

    return changed
end

function textureHotReload.check()
    local configs = require("configs")

    if configs.editor.reloadChangedTexturesOnFocus == false then
        return
    end

    local loadedState = require("loaded_state")

    if not loadedState.filename or not loadedState.map then
        return
    end

    prepare(loadedState)
    ensureReferenced(loadedState)

    local changed, decalsChanged = discoverImageChanges()

    changed = checkImages() or changed

    if decalsChanged then
        refreshDecals()
    end

    local celesteRender = require("celeste_render")

    if celesteRender.customTilesetChanged(loadedState) then
        local xmlChanged = celesteRender.tilesetXMLChanged(loadedState)
        local sources = celesteRender.loadCustomTilesetAutotiler(loadedState)
        local loadedImages = celesteRender.loadTilesetImages(sources)

        if xmlChanged or loadedImages > 0 then
            changed = true
        end
    end

    if not changed then
        return
    end

    celesteRender.clearTileSpriteQuadCache()
    celesteRender.clearScenerySpriteQuadCache()
    celesteRender.invalidateRoomCache(nil, {"tilesFg", "tilesBg", "decalsFg", "decalsBg", "canvas", "complete"})

    local selectedItem, selectedItemType = loadedState.getSelectedItem()

    celesteRender.clearBatchingTasks()
    celesteRender.forceRedrawVisibleRooms(loadedState.map.rooms, loadedState, selectedItem, selectedItemType)

    logging.info(string.format("[hotreload] Reloaded changed files (%d tracked)", state and state.total or 0))
end

return textureHotReload
