-- Example bubblesub plugin.
--
-- `sub-swap-text-note` swaps the text and the note of the subtitles chosen by
-- `-t/--target` (a subtitle selection expression, default `selected`) and
-- selects the lines it changed; the whole command is one undo step.
-- `plugin-line-count` shows the read-only half of the API. Both return a
-- table, which becomes the command's structured result (`bubblesub-cli`
-- prints it). The "Plugins" menu gets a "Subtitle tools" submenu.
--
-- Install: copy this file into `$XDG_CONFIG_HOME/bubblesub/scripts/`, then
-- run `reload-cmds` (menu: Plugins → Reload plugins) or restart bubblesub.

bubblesub.command {
    names = { "sub-swap-text-note", "swap-text-note" },
    help = "Swaps the text and the notes of given subtitles.",
    help_extra = "Notes keep line breaks as \\N, exactly like the text, so the swap is lossless.",
    args = {
        { "target", "-t", "--target", type = "selection", default = "selected",
          help = "subtitles to process" },
    },
    run = function(ctx)
        local indexes = ctx:indexes(ctx.args.target)
        if #indexes == 0 then
            ctx:fail("nothing to update")
        end

        local changed = {}
        for _, i in ipairs(indexes) do
            local event = bubblesub.events.get(i)
            if event.text ~= event.note then
                bubblesub.events.set(i, { text = event.note, note = event.text })
                changed[#changed + 1] = i
            end
        end
        if #changed == 0 then
            ctx:fail("the text and the note are identical in every line")
        end

        -- Show the user which lines changed, like `sub-set`.
        bubblesub.selection.set(changed)
        bubblesub.log(("swapped text and notes in %d subtitle(s)"):format(#changed))
        return { swapped = changed }
    end,
}

bubblesub.command {
    names = "plugin-line-count",
    help = "Logs how many subtitle lines the file has.",
    help_extra = "Shows the read-only half of the API: events, selection, the playhead and the audio selection.",
    kind = "query",
    run = function(ctx)
        local events = bubblesub.events.count()
        local selected = #bubblesub.selection.get()
        local pts = bubblesub.pts()
        bubblesub.log(("%d subtitle(s), %d selected, playhead at %d ms, default style %q")
            :format(events, selected, pts, bubblesub.default_style()))
        local start, stop = bubblesub.audio_selection()
        if start then
            bubblesub.log(("audio selection: %d..%d ms"):format(start, stop), "debug")
        end
        return { events = events, selected = selected, pts = pts }
    end,
}

bubblesub.menu("&Subtitle tools/&Swap text and notes", "sub-swap-text-note")
bubblesub.menu("&Subtitle tools/Swap in &all subtitles", "sub-swap-text-note --target=all")
bubblesub.menu("&Subtitle tools/-")
bubblesub.menu("&Subtitle tools/&Count lines", "plugin-line-count")
