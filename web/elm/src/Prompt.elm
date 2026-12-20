module Prompt exposing (Editor, Line, empty, feed, paste, snapshot)

{-| The prompt accepts one bounded ASCII invocation and keeps ten commands in this tab.
-}


type alias Line =
    { text : String, cursor : Int }


type alias Editor =
    { line : Line
    , keys : String
    , history : List Line
    , draft : Line
    , depth : Int
    }


blank : Line
blank =
    Line "" 0


empty : Editor
empty =
    Editor blank "" [] blank 0


snapshot : Editor -> Line
snapshot editor =
    editor.line


paste : String -> Editor -> Editor
paste raw editor =
    let
        current : Line
        current =
            editor.line

        inserted : String
        inserted =
            raw
                |> String.left 256
                |> String.filter (\char -> char >= ' ' && char <= '~')
                |> String.left (96 - String.length current.text)
    in
    { editor
        | line =
            Line
                (String.left current.cursor current.text ++ inserted ++ String.dropLeft current.cursor current.text)
                (current.cursor + String.length inserted)
        , keys = ""
    }


feed : String -> Editor -> ( Editor, List String )
feed chunk editor =
    String.foldl step ( editor, [] ) (String.left 256 chunk)


step : Char -> ( Editor, List String ) -> ( Editor, List String )
step char ( editor, submitted ) =
    let
        cleared : Editor
        cleared =
            { editor | keys = "" }
    in
    if editor.keys == "\u{000D}" then
        if char == '\n' then
            ( cleared, submitted )

        else
            step char ( cleared, submitted )

    else if char == '\u{000D}' || char == '\n' then
        let
            line : Line
            line =
                editor.line
        in
        ( { empty
            | history =
                if String.isEmpty line.text then
                    editor.history

                else
                    List.take 10 (Line line.text (String.length line.text) :: editor.history)
            , keys = String.fromChar char
          }
        , line.text :: submitted
        )

    else if char == '\u{001B}' || String.startsWith "\u{001B}" editor.keys then
        let
            chars : String
            chars =
                editor.keys ++ String.fromChar char
        in
        if
            List.member chars [ "\u{001B}", "\u{001B}[", "\u{001B}O" ]
                || (String.startsWith "\u{001B}[" chars && Char.isDigit char && String.length chars < 8)
        then
            ( { editor | keys = chars }, submitted )

        else
            ( move (String.dropLeft 2 chars) cleared, submitted )

    else if char == '\u{007F}' || char == '\u{0008}' then
        ( move "backspace" cleared, submitted )

    else
        ( paste (String.fromChar char) cleared, submitted )


move : String -> Editor -> Editor
move key editor =
    let
        current : Line
        current =
            editor.line

        offset : Int
        offset =
            current.cursor

        at : Int -> Editor
        at pos =
            { editor | line = { current | cursor = clamp 0 (String.length current.text) pos } }

        remove : Int -> Editor
        remove pos =
            if pos < 0 || pos >= String.length current.text then
                editor

            else
                { editor | line = Line (String.left pos current.text ++ String.dropLeft (pos + 1) current.text) pos }
    in
    case key of
        "D" ->
            at (offset - 1)

        "C" ->
            at (offset + 1)

        "H" ->
            at 0

        "1~" ->
            at 0

        "F" ->
            at (String.length current.text)

        "4~" ->
            at (String.length current.text)

        "3~" ->
            remove offset

        "backspace" ->
            remove (offset - 1)

        "A" ->
            recall (editor.depth + 1) editor

        "B" ->
            recall (editor.depth - 1) editor

        _ ->
            editor


recall : Int -> Editor -> Editor
recall depth editor =
    if depth < 0 || depth > List.length editor.history then
        editor

    else if depth == 0 then
        { editor | depth = 0, line = editor.draft }

    else
        { editor
            | depth = depth
            , line = List.drop (depth - 1) editor.history |> List.head |> Maybe.withDefault editor.line
            , draft =
                if editor.depth == 0 then
                    editor.line

                else
                    editor.draft
        }
