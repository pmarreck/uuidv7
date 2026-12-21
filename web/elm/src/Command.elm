module Command exposing (Action(..), inspect, parse)

{-| The editor handles local shortcuts. The C CLI owns option parsing.
-}


type Action
    = Inspect Bool String
    | Invoke (List String)
    | Reset


parse : Bool -> String -> Result String Action
parse nano line =
    if String.length line > 96 then
        Err "Commands may contain at most 96 characters."

    else
        case String.words line of
            [ "help" ] ->
                Ok (Invoke [ "--help" ])

            [ "reset" ] ->
                Ok Reset

            [ "new" ] ->
                Ok (Invoke [ "--hyphen" ])

            "uuidv7" :: args ->
                Ok (Invoke args)

            [ "--help" ] ->
                Ok (Invoke [ "--help" ])

            [ uuid ] ->
                inspect nano uuid

            _ ->
                Err "Start the command with uuidv7 or type help."


inspect : Bool -> String -> Result String Action
inspect nano uuid =
    let
        digits : String
        digits =
            String.replace "-" "" uuid |> String.toLower

        grouped : String
        grouped =
            String.join "-"
                [ String.left 8 digits
                , String.slice 8 12 digits
                , String.slice 12 16 digits
                , String.slice 16 20 digits
                , String.dropLeft 20 digits
                ]
    in
    if
        String.length digits
            == 32
            && String.all Char.isHexDigit digits
            && String.slice 12 13 digits
            == "7"
            && String.contains (String.slice 16 17 digits) "89ab"
            && List.member (String.toLower uuid) [ digits, grouped ]
    then
        Ok (Inspect nano grouped)

    else
        Err "Enter a UUIDv7 with 32 hex digits, optionally grouped 8-4-4-4-12. Check the version and variant."
