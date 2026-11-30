-- | A gRPC server on Go's net/http, through connect-go, so it also answers gRPC-Web and Connect.
-- |
-- | ```purescript
-- | main = do
-- |   server <- createServer
-- |   serve greeter { sayHello, listGreetings, greetEveryone, chat } server
-- |   launchIO_ do
-- |     _ <- listen { host: Host "127.0.0.1", port: Port 50051 } server
-- |     log "listening"
-- | ```
-- |
-- | A handler runs in `OmIO`, on the call's own goroutine: decode, handler, encode. Its error row
-- | holds the status codes it rejects calls with (`Rejections`); any other exception is
-- | `internal`.
-- |
-- | The server runs a handler's response stream within the call's context: once the client
-- | cancels or the deadline passes, the stream is interrupted and its finalizers run.
-- |
-- | | Method | Handler |
-- | | --- | --- |
-- | | `Unary req res` | `req -> OmIO ctx err res` |
-- | | `ServerStream req res` | `req -> Strom ctx err res` |
-- | | `ClientStream req res` | `Strom ctx err req -> OmIO ctx err res` |
-- | | `BidiStream req res` | `Strom ctx err req -> Strom ctx err res` |
module Yoga.Connect.Server
  ( Server
  , createServer
  , serve
  , serveWith
  , listen
  , describe
  , reject
  , class ServeMethods
  , serveMethods
  , class ServeMethod
  , serveMethod
  , class ServeRejecting
  , serveRejecting
  , module Yoga.Go.HTTP.Om.Server
  ) where

import Prelude

import Control.Monad.Error.Class (class MonadThrow, throwError)
import Data.Either (Either(..), either)
import Data.Symbol (class IsSymbol)
import Data.Variant (Variant)
import Data.Variant as Variant
import Effect (Effect)
import Effect.Exception (Error, error, message, throw)
import Effect.Uncurried (EffectFn1, EffectFn2, EffectFn3, EffectFn4, EffectFn5, runEffectFn1, runEffectFn2, runEffectFn3, runEffectFn4, runEffectFn5)
import Go.IO (IO, throwIO)
import Go.IO.Internal (IO(..))
import Prim.Row as Row
import Prim.RowList (class RowToList, RowList)
import Prim.RowList as RowList
import Record as Record
import Type.Equality (class TypeEquals, to)
import Type.Proxy (Proxy(..))
import Yoga.Connect.Service (BidiStream(..), ClientStream(..), Service, ServerStream(..), Unary(..), methodsOf)
import Yoga.Connect.Rejection (class Rejections, Rejected, rejections)
import Yoga.Connect.Status (Code(..), Rejections, codeNumber)
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..))
import Data.String as String
import Yoga.Go.HTTP.Om.Server (BoundAddress, Host(..), ListenOptions, Port(..))
import Yoga.Go.HTTP.OmIO (OmIO, liftIO, runOmIO)
import Yoga.OmIO.Strom (Step(..), Strom)
import Yoga.OmIO.Strom as Strom
import Yoga.OmIO.Strom.Context (Context, isDone)
import Yoga.OmIO.Strom.Scope (interrupted)
import Yoga.Protobuf.Bytes (Bytes)
import Yoga.Protobuf.Codec as Codec

-- | The routes, and once listening, the HTTP/2 server.
foreign import data Server :: Type

-- | One call a route answers: its request messages and its responses.
foreign import data Call :: Type

createServer :: Effect Server
createServer = createServerImpl

foreign import createServerImpl :: Effect Server

-- | Answers each method of the service with its handler. The handlers get no context.
serve
  :: forall methods list handlers
   . RowToList methods list
  => ServeMethods list methods handlers Unit
  => Service methods
  -> Record handlers
  -> Server
  -> Effect Unit
serve = serveWith unit

-- | Answers each method with its handler, which `ask`s for `context`.
serveWith
  :: forall methods list handlers ctx
   . RowToList methods list
  => ServeMethods list methods handlers ctx
  => ctx
  -> Service methods
  -> Record handlers
  -> Server
  -> Effect Unit
serveWith context service handlers server = serveMethods (Proxy :: Proxy list) context (methodsOf service) handlers server

-- | Binds the address and serves HTTP/1.1 and HTTP/2 without TLS in the background. While it
-- | listens, the server keeps the program running.
listen :: ListenOptions -> Server -> IO BoundAddress
listen { host: Host host, port: Port port } server = do
  bound <- IO (runEffectFn5 listenImpl Left Right host port server)
  either (throwIO <<< error) (\boundPort -> pure { address: host, port: Port boundPort }) bound

foreign import listenImpl :: EffectFn5 (String -> Either String Int) (Int -> Either String Int) String Int Server (Either String Int)

-- | Lets the server answer Connect's JSON, and gRPC's, for the services an encoded
-- | `FileDescriptorProto` describes, such as `descriptorOf @Ticker`: protojson needs their messages.
-- | `registerService` does it for a service type.
describe :: Bytes -> Server -> Effect Unit
describe descriptor server = runEffectFn4 describeImpl Left (Right unit) descriptor server >>= either (throw <<< append "the service's descriptor: ") pure

foreign import describeImpl :: EffectFn4 (String -> Either String Unit) (Either String Unit) Bytes Server (Either String Unit)

-- | Fails the call with a status code: `reject @"notFound" "no such user"`.
reject
  :: forall @code err others rest m a
   . IsSymbol code
  => Row.Cons code String others Rejections
  => Row.Cons code String rest (exception :: Error | err)
  => MonadThrow (Variant (exception :: Error | err)) m
  => String
  -> m a
reject explanation = throwError (Variant.inj (Proxy :: Proxy code) explanation)

-- | Registers a handler for each method of the row list.
class ServeMethods (list :: RowList Type) (methods :: Row Type) (handlers :: Row Type) ctx where
  serveMethods :: Proxy list -> ctx -> Record methods -> Record handlers -> Server -> Effect Unit

instance ServeMethods RowList.Nil methods handlers ctx where
  serveMethods _ _ _ _ _ = pure unit

instance
  ( IsSymbol label
  , Row.Cons label method otherMethods methods
  , Row.Cons label handler otherHandlers handlers
  , ServeMethod method handler ctx
  , ServeMethods tail methods handlers ctx
  ) =>
  ServeMethods (RowList.Cons label method tail) methods handlers ctx where
  serveMethods _ context methods handlers server = do
    serveMethod context (Record.get (Proxy :: Proxy label) methods) (Record.get (Proxy :: Proxy label) handlers) server
    serveMethods (Proxy :: Proxy tail) context methods handlers server

-- | Registers the handler of one method, by its kind, its errors going out as their labels say.
class ServeMethod method handler ctx where
  serveMethod :: ctx -> method -> handler -> Server -> Effect Unit

instance (ServeRejecting method handler ctx err, RowToList err labels, Rejections labels err) => ServeMethod method handler ctx where
  serveMethod = serveRejecting (rejections (Proxy :: Proxy labels)).encode

-- | Registers the handler of one method, by its kind, its errors going out as `rejecting` says.
class ServeRejecting :: Type -> Type -> Type -> Row Type -> Constraint
class ServeRejecting method handler ctx err | handler -> err where
  serveRejecting :: (Variant err -> Rejected) -> ctx -> method -> handler -> Server -> Effect Unit

-- | `TypeEquals` lets a handler that works in any context, `forall ctx. … OmIO ctx …`, take
-- | the server's.
instance TypeEquals ctx handlerContext => ServeRejecting (Unary request response) (request -> OmIO handlerContext err response) ctx err where
  serveRejecting rejecting context (Unary method) handler server = runEffectFn3 unaryImpl method.procedure answer server
    where
    answer call = case Codec.decode method.request (requestImpl call) of
      Left problem -> failCall call InvalidArgument (show problem)
      Right request -> runOmIO (to context) (handler request) >>= case _ of
        Left problem -> failWith rejecting method.procedure call problem
        Right response -> respondWith call method.response response

instance TypeEquals ctx handlerContext => ServeRejecting (ServerStream request response) (request -> Strom handlerContext err response) ctx err where
  serveRejecting rejecting context (ServerStream method) handler server = runEffectFn3 serverStreamImpl method.procedure answer server
    where
    answer call = case Codec.decode method.request (requestImpl call) of
      Left problem -> failCall call InvalidArgument (show problem)
      Right request -> runOmIO (to context) (respondWithStream call method.response (handler request)) >>= case _ of
        Left problem -> failWith rejecting method.procedure call problem
        Right _ -> pure unit

instance TypeEquals ctx handlerContext => ServeRejecting (ClientStream request response) (Strom handlerContext err request -> OmIO handlerContext err response) ctx err where
  serveRejecting rejecting context (ClientStream method) handler server = runEffectFn3 clientStreamImpl method.procedure answer server
    where
    answer call = runOmIO (to context) (handler (incoming call method.request)) >>= case _ of
      Left problem -> failWith rejecting method.procedure call problem
      Right response -> respondWith call method.response response

instance TypeEquals ctx handlerContext => ServeRejecting (BidiStream request response) (Strom handlerContext err request -> Strom handlerContext err response) ctx err where
  serveRejecting rejecting context (BidiStream method) handler server = runEffectFn3 bidiStreamImpl method.procedure answer server
    where
    answer call = runOmIO (to context) (respondWithStream call method.response (handler (incoming call method.request))) >>= case _ of
      Left problem -> failWith rejecting method.procedure call problem
      Right _ -> pure unit

-- | Encodes the response when the call answers with it.
respondWith :: forall response. Call -> Codec.Codec response -> response -> IO Unit
respondWith call codec response = IO (Codec.encodeEffect codec response >>= runEffectFn2 respondImpl call)

-- | Sends each response as it comes, within the call's context: once the client is gone, the
-- | stream is interrupted.
respondWithStream :: forall ctx err response. Call -> Codec.Codec response -> Strom ctx err response -> OmIO ctx err Unit
respondWithStream call codec responses = Strom.forEachWithin (contextImpl call) (sendTo call codec) responses

-- | Sends the response, and fails with `interrupted` once the client is gone.
sendTo :: forall ctx err response. Call -> Codec.Codec response -> response -> OmIO ctx err Unit
sendTo call codec response = do
  sent <- IO (Codec.encodeEffect codec response >>= runEffectFn2 sendImpl call) # liftIO
  unless sent (throwError interrupted)

-- | The client's messages, decoded as they arrive, a chunk each. A message that doesn't decode
-- | fails the stream and the call with `invalid_argument`; once the client cancels, the stream is
-- | interrupted.
incoming :: forall ctx err request. Call -> Codec.Codec request -> Strom ctx err request
incoming call codec = Strom.fromPull \_ -> pure receiveNext
  where
  receiveNext = do
    received <- IO (runEffectFn1 receiveImpl call) # liftIO
    if received then decodeReceived
    else do
      cancelled <- isDone (contextImpl call) # liftIO
      brokenOff <- IO (runEffectFn1 failedImpl call) # liftIO
      if cancelled then throwError interrupted
      else if brokenOff then throwError (Variant.inj (Proxy :: Proxy "exception") (error "the client's stream broke off"))
      else pure End

  decodeReceived = do
    bytes <- IO (runEffectFn1 receivedImpl call) # liftIO
    case Codec.decode codec bytes of
      Right request -> pure (Emit [ request ])
      Left problem -> do
        failCall call InvalidArgument (show problem) # liftIO
        throwError (Variant.inj (Proxy :: Proxy "exception") (error ("a request doesn't decode: " <> show problem)))

-- | Fails the call as the handler's error says, with its detail named in the service's package.
failWith :: forall err. (Variant err -> Rejected) -> String -> Call -> Variant (exception :: Error | err) -> IO Unit
failWith rejecting procedure call = Variant.on (Proxy :: Proxy "exception") (failCall call Internal <<< message) (rejecting >>> failRejected)
  where
  failRejected { code, message: explanation, detail } = case detail of
    Nothing -> failCall call code explanation
    Just { name, bytes } -> IO (runEffectFn5 failWithDetailImpl call (codeNumber code) explanation (packageOf procedure <> name) bytes)

-- | `ticker.v1.` of `/ticker.v1.Ticker/Watch`.
packageOf :: String -> String
packageOf procedure = case String.indexOf (Pattern "/") (String.drop 1 procedure) of
  Just slash -> do
    let service = String.take slash (String.drop 1 procedure)
    case String.lastIndexOf (Pattern ".") service of
      Just dot -> String.take (dot + 1) service
      Nothing -> ""
  Nothing -> ""

failCall :: Call -> Code -> String -> IO Unit
failCall call code explanation = IO (runEffectFn3 failImpl call (codeNumber code) explanation)

foreign import unaryImpl :: EffectFn3 String (Call -> IO Unit) Server Unit
foreign import serverStreamImpl :: EffectFn3 String (Call -> IO Unit) Server Unit
foreign import clientStreamImpl :: EffectFn3 String (Call -> IO Unit) Server Unit
foreign import bidiStreamImpl :: EffectFn3 String (Call -> IO Unit) Server Unit

-- | The request of a unary or server-streaming call.
foreign import requestImpl :: Call -> Bytes

-- | Done once the client cancels the call or its deadline passes.
foreign import contextImpl :: Call -> Context

-- | Whether the call has failed, such as when the client's stream broke off.
foreign import failedImpl :: EffectFn1 Call Boolean

foreign import respondImpl :: EffectFn2 Call Bytes Unit

-- | `false` once the client is gone.
foreign import sendImpl :: EffectFn2 Call Bytes Boolean

-- | `true` with a message from the client, `false` once it has sent all of them.
foreign import receiveImpl :: EffectFn1 Call Boolean

-- | The message `receiveImpl` got.
foreign import receivedImpl :: EffectFn1 Call Bytes

-- | The first failure wins; a call that failed answers with it, whatever the handler returns.
foreign import failImpl :: EffectFn3 Call Int String Unit

-- | `failImpl` with an error detail: a message of the type, and its encoding.
foreign import failWithDetailImpl :: EffectFn5 Call Int String String Bytes Unit
