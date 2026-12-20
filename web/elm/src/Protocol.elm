module Protocol exposing (Pair, Reply(..), ResultRow, Row, Sample, decodeReply, sampleDecoder)

import Json.Decode as Decode exposing (Decoder, field, int, string)


type alias ResultRow =
    { id : String, digits : String, utc : String, command : String }


type alias Row =
    { id : String, utc : String, counter : String }


type alias Pair =
    { a : Row, b : Row, index : Int }


type alias Sample =
    { result : ResultRow, pair : Pair }


type Reply
    = Online
    | Offline String
    | FormOnly
    | Keys String
    | Paste String
    | Inspected Int ResultRow
    | Generated Int ResultRow String String
    | Compared Int Pair
    | Copied Int String
    | Failed Int String


row : Decoder Row
row =
    Decode.map3 Row (field "id" string) (field "utc" string) (field "counter" string)


pair : Decoder Pair
pair =
    Decode.map3 Pair (field "a" row) (field "b" row) (field "index" int)


result : Decoder ResultRow
result =
    Decode.map4 ResultRow (field "id" string) (field "digits" string) (field "utc" string) (field "command" string)


sampleDecoder : Decoder Sample
sampleDecoder =
    Decode.map2 Sample (field "result" result) (field "pair" pair)


decodeReply : Decoder Reply
decodeReply =
    field "tag" string
        |> Decode.andThen
            (\tag ->
                case tag of
                    "ready" ->
                        Decode.succeed Online

                    "offline" ->
                        Decode.map Offline (field "message" string)

                    "formOnly" ->
                        Decode.succeed FormOnly

                    "keys" ->
                        Decode.map Keys (field "text" string)

                    "paste" ->
                        Decode.map Paste (field "text" string)

                    "inspected" ->
                        Decode.map2 Inspected (field "seq" int) (field "result" result)

                    "generated" ->
                        Decode.map4 Generated (field "seq" int) (field "result" result) (field "time" string) (field "source" string)

                    "compared" ->
                        Decode.map2 Compared (field "seq" int) (field "pair" pair)

                    "copied" ->
                        Decode.map2 Copied (field "seq" int) (field "message" string)

                    "failed" ->
                        Decode.map2 Failed (field "seq" int) (field "message" string)

                    _ ->
                        Decode.fail ("Unknown response " ++ tag)
            )
