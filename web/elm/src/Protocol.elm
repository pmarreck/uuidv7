module Protocol exposing (Observation, Pair, Reply(..), ResultRow, Row, Sample, Transcript, decodeReply, sampleDecoder)

import Json.Decode as Decode exposing (Decoder, field, int, string)


type alias ResultRow =
    { id : String, digits : String, utc : String, command : String }


type alias Row =
    { id : String, utc : String, counter : String }


type alias Pair =
    { a : Row, b : Row, index : Int }


type alias Sample =
    { result : ResultRow, pair : Pair }


type alias Observation =
    { result : ResultRow, nano : Bool, time : Maybe String, source : String }


type alias Transcript =
    { status : Int, output : String }


type Reply
    = Online
    | Offline String
    | FormOnly
    | Keys String
    | Paste String
    | Inspected Int ResultRow
    | Executed Int Transcript (Maybe Observation)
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


observation : Decoder Observation
observation =
    Decode.map4 Observation
        (field "result" result)
        (field "nano" Decode.bool)
        (field "time" (Decode.nullable string))
        (field "source" string)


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

                    "executed" ->
                        Decode.map3 Executed
                            (field "seq" int)
                            (Decode.map2 Transcript (field "status" int) (field "output" string))
                            (field "observation" (Decode.nullable observation))

                    "compared" ->
                        Decode.map2 Compared (field "seq" int) (field "pair" pair)

                    "copied" ->
                        Decode.map2 Copied (field "seq" int) (field "message" string)

                    "failed" ->
                        Decode.map2 Failed (field "seq" int) (field "message" string)

                    _ ->
                        Decode.fail ("Unknown response " ++ tag)
            )
