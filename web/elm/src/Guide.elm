module Guide exposing (Demo, Msg(..), Status(..), fraction, initial, view)

import Html exposing (Html, article, button, code, div, fieldset, form, h2, input, label, legend, node, output, p, section, span, strong, text)
import Html.Attributes exposing (attribute, checked, class, disabled, for, hidden, id, maxlength, required, spellcheck, type_, value)
import Html.Events exposing (onCheck, onClick, onInput, onSubmit)
import Json.Decode
import Protocol exposing (Pair, ResultRow, Row, Sample)


type Status
    = Starting
    | Ready
    | NoTerminal
    | Unavailable String


type alias Demo =
    { status : Status
    , input : String
    , result : ResultRow
    , nano : Bool
    , pair : Pair
    , gap : Int
    , copy : String
    , clock : String
    , error : String
    , transcript : Maybe Protocol.Transcript
    }


type Msg
    = Edited String
    | Submit Bool
    | New
    | ResetSample
    | Copy
    | Delay Int
    | Received Json.Decode.Value


initial : Sample -> Demo
initial sample =
    Demo Starting sample.result.id sample.result False sample.pair 1 "Copy command" "" "" Nothing


fraction : String -> String
fraction digits =
    String.right 6 digits |> String.toInt |> Maybe.withDefault 0 |> String.fromInt


statusText : Status -> String
statusText status =
    case status of
        Starting ->
            "Loading WebAssembly"

        Ready ->
            "Local WASM"

        NoTerminal ->
            "Local WASM · form only"

        Unavailable reason ->
            "WebAssembly unavailable · " ++ reason


view : Demo -> Html Msg
view demo =
    let
        inactive : Bool
        inactive =
            demo.status /= Ready && demo.status /= NoTerminal
    in
    div [ id "demo" ]
        [ article [ id "inspector", attribute "aria-label" "UUIDv7 inspector" ]
            [ div [ class "row cap" ]
                [ strong [] [ text "UUIDv7 inspector" ], span [ id "status" ] [ text (statusText demo.status) ] ]
            , face demo.nano demo.result
            , div [ class "result", attribute "aria-live" "polite" ]
                [ div [] [ div [ class "cap" ] [ text "UTC instant" ], output [ id "utc" ] [ text demo.result.utc ] ]
                , div []
                    [ div [ class "cap" ]
                        [ text "Unix "
                        , span [ id "unit" ]
                            [ text
                                (if demo.nano then
                                    "nanoseconds"

                                 else
                                    "milliseconds"
                                )
                            ]
                        ]
                    , output [ id "digits" ] [ text demo.result.digits ]
                    ]
                ]
            , controls inactive demo
            , section [ id "terminal", hidden (demo.status /= Ready) ]
                [ div [ class "cap" ] [ text "Ghostty · C CLI in WebAssembly" ]
                , p []
                    [ text "Try "
                    , code [] [ text "uuidv7 --help" ]
                    , text " or paste a UUID. Use new to generate an ID and reset to clear the counter. This page runs uuidv7 with space-separated arguments. There’s no shell, disk access or daemon."
                    ]
                , div [ id "tty", attribute "aria-label" "UUIDv7 prompt" ] []
                , commandOutput demo.transcript
                ]
            ]
        , div [ class "comparison" ]
            [ p [ class "note" ]
                [ strong [] [ text "Generate new" ]
                , text " reads Temporal.Now.instant().epochNanoseconds when available and falls back to Date.now(). Browsers can round the time. At millisecond or microsecond boundaries the demo randomizes the last six or three digits respectively. Those digits are illustrative only. The Zig core runs locally and the counter stays in this tab. No ID leaves the page."
                ]
            , compareView inactive demo.pair demo.gap
            ]
        ]


commandOutput : Maybe Protocol.Transcript -> Html Msg
commandOutput transcript =
    case transcript of
        Nothing ->
            text ""

        Just reply ->
            let
                long : Bool
                long =
                    String.length reply.output > 96
            in
            div [ attribute "role" "status" ]
                [ div [ id "cli-status", class "cap" ] [ text ("Exit " ++ String.fromInt reply.status) ]
                , Html.pre
                    [ id "cli-output"
                    , attribute "aria-label" "Command output"
                    , class
                        (if long then
                            "scrollable"

                         else
                            "sr-only"
                        )
                    , Html.Attributes.tabindex
                        (if long then
                            0

                         else
                            -1
                        )
                    ]
                    [ text reply.output ]
                ]


controls : Bool -> Demo -> Html Msg
controls inactive demo =
    fieldset [ id "controls", disabled inactive ]
        [ legend [] [ text "Try another ID" ]
        , form [ id "inspect", onSubmit (Submit demo.nano) ]
            [ label [ for "input" ] [ text "Paste a UUIDv7, with or without hyphens" ]
            , div [ class "entry" ]
                [ input [ id "input", attribute "autocomplete" "off", spellcheck False, attribute "autocapitalize" "off", maxlength 64, required True, value demo.input, onInput Edited ] []
                , button [ class "main", type_ "submit" ] [ text "Inspect ↵" ]
                , button [ id "generate", type_ "button", onClick New ] [ text "Generate new" ]
                , button [ id "reset", type_ "button", onClick ResetSample ] [ text "Reset" ]
                ]
            ]
        , p [ id "clock", attribute "role" "status" ] [ text demo.clock ]
        , p [ id "error", attribute "role" "alert" ] [ text demo.error ]
        , label [ class "switch" ]
            [ input [ id "ns", type_ "checkbox", attribute "aria-describedby" "warning", checked demo.nano, onCheck Submit ] []
            , text " Decode this project’s nanoseconds"
            ]
        , p [ id "warning" ] [ text "Use this only for IDs from the project’s default generator. Other UUIDv7s can store random or counter bits here. The layout cannot be detected from the ID." ]
        , div [ class "row cli" ]
            [ code [ id "command" ] [ text demo.result.command ]
            , button [ id "copy", type_ "button", onClick Copy ] [ text demo.copy ]
            ]
        ]


face : Bool -> ResultRow -> Html Msg
face nano result =
    let
        uuid : String
        uuid =
            result.id
    in
    div
        [ class "face"
        , id "face"
        , attribute "data-precision"
            (if nano then
                "ns"

             else
                "ms"
            )
        ]
        [ div [ id "uuid" ]
            [ node "mark" [ id "prefix" ] [ text (String.left 13 uuid) ]
            , span [ id "tail" ]
                (if nano then
                    [ text (String.slice 13 15 uuid)
                    , span [ class "full" ] [ text (String.slice 15 18 uuid) ]
                    , text "-"
                    , span [ class "right" ] [ text (String.slice 19 20 uuid) ]
                    , span [ class "full" ] [ text (String.slice 20 21 uuid) ]
                    , span [ class "left" ] [ text (String.slice 21 22 uuid) ]
                    , text (String.dropLeft 22 uuid)
                    ]

                 else
                    [ text (String.dropLeft 13 uuid) ]
                )
            ]
        , div [ class "rail", attribute "aria-hidden" "true" ] [ span [] [], span [ class "high" ] [], span [ class "low" ] [] ]
        , div [ class "labels" ]
            [ span [] [ text "48 bits · Unix ms" ]
            , span [ class "portable" ] [ text "80 bits · version, variant & payload" ]
            , span [ class "precise" ] [ text "20 bits · +", span [ id "fraction" ] [ text (fraction result.digits) ], text " ns" ]
            , span [ class "precise" ] [ text "54 bits · counter" ]
            ]
        , p [ class "precise" ] [ text "Gold shows the nanoseconds within the millisecond. The gaps skip 4 version bits and 2 variant bits. A half underline means only 2 of that digit’s 4 bits count toward the time." ]
        ]


compareView : Bool -> Pair -> Int -> Html Msg
compareView inactive pair gap =
    section [ id "compare", attribute "aria-labelledby" "pairTitle" ]
        [ h2 [ id "pairTitle" ] [ text "Two UUIDs in one millisecond" ]
        , p [] [ text "The generator makes A first. Change the delay before B and watch the gold highlight move to the first hex digit that decides their order." ]
        , fieldset [ id "pairControls", disabled inactive ]
            [ legend [] [ text "Time between IDs" ]
            , preset "sameMs" "Same millisecond" (gap > 0) 1
            , preset "sameNs" "Same nanosecond" (gap == 0) 0
            , label [ for "gap" ] [ text "Delay before B" ]
            , input [ id "gap", type_ "range", Html.Attributes.min "0", Html.Attributes.max "1000", value (String.fromInt gap), onInput (String.toInt >> Maybe.withDefault gap >> Delay) ] []
            , output [ id "gapValue", for "gap" ] [ text ("+" ++ String.fromInt gap ++ " ns") ]
            ]
        , div [ id "pair", attribute "aria-live" "polite", attribute "aria-atomic" "true" ]
            [ row "a" pair.index pair.a
            , row "b" pair.index pair.b
            , p [ id "later", hidden (gap == 0) ] [ strong [] [ text "Time decides." ], text " Both IDs have the same millisecond prefix. B has a later nanosecond offset, so it sorts after A even though its new counter starts lower." ]
            , p [ id "tied", hidden (gap > 0) ] [ strong [] [ text "The counter decides a tie." ], text " When the timestamps match, the generator increments the counter by one, so B is distinct and still sorts after A." ]
            ]
        , p [ class "note" ] [ text "This demo gives the Zig core fixed clock readings and counter seeds so you can repeat the comparison. In live use, the generator picks a fresh random seed when time advances. The demo has its own counter, separate from Generate new." ]
        ]


preset : String -> String -> Bool -> Int -> Html Msg
preset key labelText pressed gap =
    button
        [ id key
        , type_ "button"
        , attribute "aria-pressed"
            (if pressed then
                "true"

             else
                "false"
            )
        , onClick (Delay gap)
        ]
        [ text labelText ]


row : String -> Int -> Row -> Html Msg
row key index data =
    div [ class "pairRow" ]
        [ node "b" [] [ text (String.toUpper key) ]
        , span [ class "pairId" ]
            [ span [ id (key ++ "Before") ] [ text (String.left index data.id) ]
            , node "mark" [ id (key ++ "Digit") ] [ text (String.slice index (index + 1) data.id) ]
            , span [ id (key ++ "After") ] [ text (String.dropLeft (index + 1) data.id) ]
            ]
        , node "time" [ id (key ++ "Time") ] [ text data.utc ]
        , span [] [ text "Counter ", strong [ id (key ++ "Counter") ] [ text data.counter ] ]
        ]
