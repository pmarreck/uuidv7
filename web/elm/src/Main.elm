port module Main exposing (Model, main)

import Browser
import Command exposing (Action(..))
import Guide
import Html exposing (Html)
import Json.Decode as Decode
import Json.Encode as Encode
import LineEditor as Prompt
import Protocol exposing (Reply(..), ResultRow, Sample)


port request : Encode.Value -> Cmd msg


port response : (Decode.Value -> msg) -> Sub msg


type Model
    = Invalid Decode.Error
    | Page State


type alias State =
    { sample : Sample
    , demo : Guide.Demo
    , serial : Int
    , pending : Pending
    , generated : Maybe Generation
    , editor : Prompt.Editor
    }


type Pending
    = Idle
    | Reading Bool
    | Executing String
    | Comparing Int
    | Copying


type alias Generation =
    { id : String, time : String, source : String, note : String }


freshPrompt : Prompt.Editor
freshPrompt =
    Prompt.init { limit = 96, historyLimit = 10 }


main : Program Decode.Value Model Guide.Msg
main =
    Browser.element
        { init = init
        , update = update
        , subscriptions = \_ -> response Guide.Received
        , view = view
        }


init : Decode.Value -> ( Model, Cmd Guide.Msg )
init flags =
    case Decode.decodeValue Protocol.sampleDecoder flags of
        Ok sample ->
            ( Page (State sample (Guide.initial sample) 0 Idle Nothing freshPrompt), Cmd.none )

        Err problem ->
            ( Invalid problem, Cmd.none )


view : Model -> Html Guide.Msg
view model =
    case model of
        Invalid problem ->
            Html.pre [] [ Html.text (Decode.errorToString problem) ]

        Page state ->
            Guide.view state.demo


send : Int -> String -> List ( String, Encode.Value ) -> Cmd Guide.Msg
send serial tag fields =
    request (Encode.object (( "seq", Encode.int serial ) :: ( "tag", Encode.string tag ) :: fields))


start : State -> Pending -> String -> List ( String, Encode.Value ) -> ( Model, Cmd Guide.Msg )
start state pending tag fields =
    ( Page { state | serial = state.serial + 1, pending = pending }
    , send (state.serial + 1) tag fields
    )


prompt : Prompt.Editor -> List ( String, Encode.Value )
prompt editor =
    let
        line : { text : String, cursor : Int }
        line =
            Prompt.snapshot editor
    in
    [ ( "text", Encode.string line.text ), ( "cursor", Encode.int line.cursor ) ]


edit : State -> Prompt.Editor -> ( Model, Cmd Guide.Msg )
edit state editor =
    ( Page { state | editor = editor }, send state.serial "edit" (prompt editor) )


display : State -> Guide.Demo -> String -> String -> ( Model, Cmd Guide.Msg )
display state demo command output =
    ( Page { state | demo = demo, pending = Idle, serial = state.serial + 1 }
    , send (state.serial + 1) "print" (( "command", Encode.string command ) :: ( "output", Encode.string output ) :: prompt state.editor)
    )


problemResult : State -> String -> ( Model, Cmd Guide.Msg )
problemResult state message =
    let
        demo : Guide.Demo
        demo =
            state.demo
    in
    display state { demo | error = message ++ " The last result is still shown.", transcript = Nothing } "" message


run : State -> Result String Action -> ( Model, Cmd Guide.Msg )
run state command =
    case command of
        Err message ->
            problemResult state message

        Ok (Inspect nano uuid) ->
            start state (Reading nano) "inspect" [ ( "id", Encode.string uuid ), ( "nano", Encode.bool nano ) ]

        Ok (Invoke args) ->
            start state
                (Executing (String.join " " ("uuidv7" :: args)))
                "execute"
                [ ( "nano", Encode.bool state.demo.nano ), ( "args", Encode.list Encode.string args ) ]

        Ok Reset ->
            let
                demo : Guide.Demo
                demo =
                    Guide.initial state.sample

                ( cleared, show ) =
                    display { state | generated = Nothing, editor = freshPrompt } { demo | status = state.demo.status } demo.result.command demo.result.digits
            in
            ( cleared, Cmd.batch [ show, send state.serial "reset" [] ] )


update : Guide.Msg -> Model -> ( Model, Cmd Guide.Msg )
update msg model =
    case model of
        Invalid _ ->
            ( model, Cmd.none )

        Page state ->
            change msg state state.demo


change : Guide.Msg -> State -> Guide.Demo -> ( Model, Cmd Guide.Msg )
change msg state demo =
    case msg of
        Guide.Edited raw ->
            ( Page { state | demo = { demo | input = raw, error = "" }, serial = state.serial + 1, pending = Idle }, Cmd.none )

        Guide.Submit nano ->
            run state (Command.inspect nano (String.trim demo.input))

        Guide.New ->
            run state (Ok (Invoke [ "--hyphen" ]))

        Guide.ResetSample ->
            run state (Ok Reset)

        Guide.Copy ->
            start state Copying "copy" [ ( "text", Encode.string demo.result.command ) ]

        Guide.Delay gap ->
            start state (Comparing gap) "compare" [ ( "gap", Encode.int gap ) ]

        Guide.Received json ->
            case Decode.decodeValue Protocol.decodeReply json of
                Ok reply ->
                    receive reply state demo

                Err problem ->
                    problemResult state (Decode.errorToString problem)


receive : Reply -> State -> Guide.Demo -> ( Model, Cmd Guide.Msg )
receive reply state demo =
    let
        set : Guide.Demo -> ( Model, Cmd Guide.Msg )
        set next =
            ( Page { state | demo = next, pending = Idle }, Cmd.none )

        stale : ( Model, Cmd Guide.Msg )
        stale =
            ( Page state, Cmd.none )
    in
    case reply of
        Online ->
            ( Page { state | demo = { demo | status = Guide.Ready } }
            , send state.serial "mount" [ ( "command", Encode.string demo.result.command ), ( "output", Encode.string demo.result.digits ) ]
            )

        Offline message ->
            set { demo | status = Guide.Unavailable message }

        FormOnly ->
            ( Page { state | demo = { demo | status = Guide.NoTerminal } }, Cmd.none )

        Keys chunk ->
            let
                ( editor, submissions ) =
                    Prompt.feed chunk state.editor
            in
            case submissions of
                [] ->
                    edit state editor

                [ line ] ->
                    run { state | editor = editor } (Command.parse demo.nano line)

                _ ->
                    problemResult state "Enter one command at a time."

        Paste chunk ->
            edit state (Prompt.paste chunk state.editor)

        Inspected serial result ->
            case state.pending of
                Reading nano ->
                    if serial == state.serial then
                        display state (success demo nano result state.generated) result.command result.digits

                    else
                        stale

                _ ->
                    stale

        Executed serial transcript observation ->
            case state.pending of
                Executing command ->
                    if serial == state.serial then
                        finish state demo command transcript observation

                    else
                        stale

                _ ->
                    stale

        Compared serial pair ->
            case state.pending of
                Comparing gap ->
                    if serial == state.serial then
                        set { demo | pair = pair, gap = gap }

                    else
                        stale

                _ ->
                    stale

        Copied serial label ->
            if serial == state.serial && state.pending == Copying then
                set { demo | copy = label }

            else
                stale

        Failed serial message ->
            if serial == state.serial then
                problemResult state message

            else
                stale


finish : State -> Guide.Demo -> String -> Protocol.Transcript -> Maybe Protocol.Observation -> ( Model, Cmd Guide.Msg )
finish state demo command transcript observation =
    let
        show : Guide.Demo -> Maybe Generation -> ( Model, Cmd Guide.Msg )
        show next generated =
            display { state | generated = generated }
                { next | transcript = Just transcript, error = "" }
                command
                (if String.length transcript.output > 96 then
                    String.left 78 (List.head (String.lines transcript.output) |> Maybe.withDefault "") ++ "\nFull output below the prompt."

                 else
                    String.trimRight transcript.output
                )
    in
    case observation of
        Nothing ->
            show demo state.generated

        Just observed ->
            let
                info : Maybe Generation
                info =
                    case observed.time of
                        Just time ->
                            Just (generation observed.result.id time observed.source state.generated)

                        Nothing ->
                            state.generated
            in
            show (success demo observed.nano observed.result info) info


generation : String -> String -> String -> Maybe Generation -> Generation
generation uuid time source prior =
    case prior of
        Just last ->
            if last.time == time then
                Generation uuid time last.source ("The generator kept the previous time and incremented the counter. " ++ last.source)

            else
                Generation uuid time source source

        Nothing ->
            Generation uuid time source source


success : Guide.Demo -> Bool -> ResultRow -> Maybe Generation -> Guide.Demo
success demo nano result generated =
    let
        note : String
        note =
            case generated of
                Just info ->
                    if result.id == info.id then
                        info.note ++ " Encoded offset " ++ Guide.fraction info.time ++ " ns into the millisecond."

                    else
                        ""

                Nothing ->
                    ""
    in
    { demo | result = result, input = result.id, nano = nano, error = "", copy = "Copy command", clock = note, transcript = Nothing }
