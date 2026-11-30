module Test.Yoga.Connect.JsonCallSpec where

import Prelude

import Data.Generic.Rep (class Generic)
import Data.Int64 (Int64)
import Data.Map (Map)
import Data.Maybe (Maybe)
import Data.String (Pattern(..))
import Data.String as String
import Effect.Aff (Aff)
import Effect.Class (liftEffect)
import Effect.Uncurried (EffectFn2, runEffectFn2)
import Go.IO (toAff)
import Test.Spec (Spec, describe, it)
import Test.Spec.Assertions (shouldEqual, shouldSatisfy)
import Yoga.Connect.Om (type (:=), Handler, Host(..), Message, Named, OneOf, Port(..), Service, Unary, ask, createServer, handle, listen, registerService, reject)

spec :: Spec Unit
spec = describe "Connect's JSON" do
  it "answers a JSON request with JSON: names in lowerCamelCase, enums by name, 64-bit integers as strings, maps as objects" do
    answer <- startPricing >>= postJson "/test.v1.Pricing/Quote" order
    answer `shouldEqual` """{"customer":{"id":"ada","tier":"TIER_GOLD"},"totalCents":"9007199254740993","quantities":{"apple":3,"pear":1},"labels":{"7":"seven"},"note":"","pickup":true}"""

  it "leaves out the fields at their default, but a nested message and the oneof's choice" do
    answer <- startPricing >>= postJson "/test.v1.Pricing/Quote" """{}"""
    answer `shouldEqual` """{"customer":{},"courier":""}"""

  it "reads field names in snake case too, and enums by their numbers" do
    answer <- startPricing >>= postJson "/test.v1.Pricing/Quote" """{"customer":{"id":"bo","tier":1},"total_cents":"5"}"""
    answer `shouldEqual` """{"customer":{"id":"bo","tier":"TIER_SILVER"},"totalCents":"5","courier":""}"""

  it "fails a request that isn't the message with invalid_argument" do
    answer <- startPricing >>= postJson "/test.v1.Pricing/Quote" """{"totalCents":"many"}"""
    answer `shouldSatisfy` String.contains (Pattern "400 invalid_argument: ")

  it "sends a rejection as Connect's JSON error" do
    answer <- startPricing >>= postJson "/test.v1.Pricing/Quote" """{"customer":{"id":"nobody"}}"""
    answer `shouldEqual` "404 not_found: who is nobody?"
  where
  order = """{"customer":{"id":"ada","tier":"TIER_GOLD"},"total_cents":"9007199254740993","quantities":{"pear":1,"apple":3},"labels":{"7":"seven"},"note":"","pickup":true}"""

type Pricing = Service "test.v1.Pricing" { quote :: Quoting }

type Quoting = Unary Order Order (notFound :: String)

data Tier = Regular | Silver | Gold

derive instance Generic Tier _

type Order = Named "Order" (Message
  { customer :: 1 := Named "Customer" (Message { id :: 1 := String, tier :: 2 := Tier })
  , totalCents :: 2 := Int64
  , quantities :: 3 := Map String Int
  , labels :: 4 := Map Int String
  , note :: 5 := Maybe String
  , delivery :: OneOf (courier :: 6 := String, pickup :: 7 := Boolean)
  })

-- | Answers with the order it got, so the answer is what the server read of the request.
quote :: Handler Quoting ()
quote = handle do
  { request } <- ask
  when (request.customer.id == "nobody") do
    reject @"notFound" "who is nobody?"
  pure request

startPricing :: Aff String
startPricing = toAff do
  server <- createServer # liftEffect
  registerService @Pricing { quote } server # liftEffect
  bound <- listen { host: Host "127.0.0.1", port: Port 0 } server
  pure ("http://127.0.0.1:" <> show (portNumber bound.port))
  where
  portNumber (Port number) = number

-- | The JSON the server answers with, without its spaces, or the status, code and message of
-- | the error it answers with.
postJson :: String -> String -> String -> Aff String
postJson procedure body base = runEffectFn2 postJsonImpl (base <> procedure) body # liftEffect

foreign import postJsonImpl :: EffectFn2 String String String
