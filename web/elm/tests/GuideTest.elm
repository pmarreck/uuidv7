module GuideTest exposing (suite)

import Command
import Expect
import Guide
import Json.Decode as Decode
import LineEditor as Prompt
import Protocol
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Select


freshPrompt : Prompt.Editor
freshPrompt =
    Prompt.init { limit = 96, historyLimit = 10 }


sample : String
sample =
    "018bcfe5-687b-76f8-954d-0b2ef7e55687"


suite : Test
suite =
    describe "UUIDv7 guide"
        [ test "passes the original compact ID and flags to the command" <|
            \_ ->
                Command.parse False "uuidv7 --extract-timestamp-ns 018BCFE5687B76F8954D0B2EF7E55687"
                    |> Expect.equal (Ok (Command.Invoke [ "--extract-timestamp-ns", "018BCFE5687B76F8954D0B2EF7E55687" ]))
        , test "the form still normalizes a compact ID" <|
            \_ ->
                Command.inspect True "018BCFE5687B76F8954D0B2EF7E55687"
                    |> Expect.equal (Ok (Command.Inspect True sample))
        , test "help and arbitrary options reach main in order" <|
            \_ ->
                List.map (Command.parse False) [ "uuidv7 --help", "help", "uuidv7 1 --unknown - -- 2" ]
                    |> Expect.equal
                        [ Ok (Command.Invoke [ "--help" ])
                        , Ok (Command.Invoke [ "--help" ])
                        , Ok (Command.Invoke [ "1", "--unknown", "-", "--", "2" ])
                        ]
        , test "rejects the wrong variant, even with a version 7 nibble" <|
            \_ ->
                Command.parse False "018bcfe5-687b-76f8-154d-0b2ef7e55687"
                    |> Expect.err
        , test "a different timestamp and counter are accepted" <|
            \_ ->
                Command.parse True "00000000-0001-7000-8000-000000000003"
                    |> Expect.equal (Ok (Command.Inspect True "00000000-0001-7000-8000-000000000003"))
        , test "unknown response tags surface an error" <|
            \_ ->
                Decode.decodeString Protocol.decodeReply "{\"tag\":\"unexpected\"}"
                    |> Expect.err
        , test "wrong type and missing fields are rejected" <|
            \_ ->
                [ "{\"tag\":\"inspected\",\"seq\":1}", "{\"tag\":\"keys\",\"text\":12}" ]
                    |> List.map (Decode.decodeString Protocol.decodeReply >> Result.toMaybe)
                    |> Expect.equal [ Nothing, Nothing ]
        , test "decode actual key chunks" <|
            \_ ->
                Decode.decodeString Protocol.decodeReply "{\"tag\":\"keys\",\"text\":\"new\"}"
                    |> Expect.equal (Ok (Protocol.Keys "new"))
        , test "use both sub-millisecond fields and leave the version and variant gaps" <|
            \_ ->
                let
                    result : Protocol.ResultRow
                    result =
                        Protocol.ResultRow sample "1700000000123456789" "2023-11-14T22:13:20.123456789Z" "uuidv7"

                    row : Protocol.Row
                    row =
                        Protocol.Row sample result.utc "41"

                    demo : Guide.Demo
                    demo =
                        Guide.initial (Protocol.Sample result (Protocol.Pair row row 35))
                in
                Guide.view { demo | nano = True }
                    |> Query.fromHtml
                    |> Query.find [ Select.id "face" ]
                    |> Query.has
                        [ Select.text "456789"
                        , Select.all [ Select.class "right", Select.containing [ Select.text "9" ] ]
                        , Select.all [ Select.class "left", Select.containing [ Select.text "4" ] ]
                        , Select.all [ Select.class "full", Select.containing [ Select.text "6f8" ] ]
                        , Select.all [ Select.class "full", Select.containing [ Select.text "5" ] ]
                        ]
        , test "submit the entire edited line with a split left arrow and CRLF" <|
            \_ ->
                Prompt.feed "nw\u{001B}[" freshPrompt
                    |> Tuple.first
                    |> Prompt.feed "De\u{000D}\n"
                    |> Tuple.second
                    |> Expect.equal [ "new" ]
        , test "Home, Delete, paste, End, Backspace and boundaries" <|
            \_ ->
                Prompt.feed "xew!\u{001B}[H\u{007F}\u{001B}[3~" freshPrompt
                    |> Tuple.first
                    |> Prompt.paste "n\n"
                    |> Prompt.feed "\u{001B}[F\u{001B}[C\u{0008}"
                    |> Tuple.first
                    |> Prompt.snapshot
                    |> Expect.equal { text = "new", cursor = 3 }
        , test "prompt prefix occupies five cells before the input wraps" <|
            \_ ->
                Prompt.paste "new" freshPrompt
                    |> Prompt.position { columns = 8, prefix = 5 }
                    |> Expect.equal { row = 1, column = 0 }
        , test "history restores the draft and insertion index" <|
            \_ ->
                Prompt.feed "help\u{000D}nw\u{001B}[D\u{001B}[A\u{001B}[B" freshPrompt
                    |> Tuple.first
                    |> Prompt.snapshot
                    |> Expect.equal { text = "nw", cursor = 1 }
        ]
