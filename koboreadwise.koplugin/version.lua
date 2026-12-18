-- The release this plugin comes from. The release workflow
-- (.github/workflows/release.yml) writes the tag here in the zip it
-- publishes. A source checkout returns nil: a development build, which
-- Readwise > Update cannot compare with a release. updater.lua reads this
-- file as text; nothing runs it.
return nil
