local ADDON = ...
local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:SetScript("OnEvent", function(self, event, name)
    if name ~= ADDON then return end
    self:UnregisterEvent(event)
    MinimalSummonsDB = MinimalSummonsDB or {}
    MinimalSummonsCharacterDB = MinimalSummonsCharacterDB or {}
end)
