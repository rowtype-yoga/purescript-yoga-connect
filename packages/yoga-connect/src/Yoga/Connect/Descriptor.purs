-- | The `FileDescriptorProto` of a service type: protocol buffers' own description of the
-- | `.proto` that `printProto` prints, encoded.
-- |
-- | ```purescript
-- | bytes = descriptorOf @Ticker
-- | ```
-- |
-- | It's what tells Go's protojson the service's messages, so that the server answers Connect's
-- | JSON: field names in lowerCamelCase, enums by their values' names, 64-bit integers as
-- | strings, maps as objects.
module Yoga.Connect.Descriptor
  ( descriptorOf
  , serviceDescriptor
  ) where

import Prelude

import Data.Array as Array
import Data.Maybe (Maybe(..), maybe)
import Data.Symbol (class IsSymbol, reflectSymbol)
import Prim.RowList (class RowToList)
import Type.Proxy (Proxy(..))
import Yoga.Connect.Message (type (:=), Message)
import Yoga.Connect.Proto (Declaration(..), ProtoFile, Rpc, enumValueName, firstNumber, memberFields, protoFile, snakeCase, typeName)
import Yoga.Connect.Protobuf (Cardinality(..), FieldShape, Member(..), MessageShape, ValueKind(..), encode)
import Yoga.Connect.Schema (class ServiceMethods, class ServiceType, MethodShape, methodNameOf, methodShapes)
import Yoga.Protobuf.Bytes (Bytes)

descriptorOf
  :: forall @service name methods list connect
   . ServiceType service name methods
  => IsSymbol name
  => RowToList methods list
  => ServiceMethods list connect
  => Bytes
descriptorOf = serviceDescriptor (reflectSymbol (Proxy :: Proxy name)) (methodShapes (Proxy :: Proxy list))

-- | The descriptor of the service with this full name and these methods.
serviceDescriptor :: String -> Array { name :: String, schema :: MethodShape } -> Bytes
serviceDescriptor fullName methods = encode @FileDescriptor (describeFile fullName (protoFile fullName methods))

-- The parts of google/protobuf/descriptor.proto a `.proto` of ours needs. Its fields are proto2's, which
-- say a value is there even at its default: an enum value numbered 0 is `Just 0`.

type FileDescriptor = Message
  { name :: 1 := String
  , package :: 2 := String
  , messageType :: 4 := Array MessageDescriptor
  , enumType :: 5 := Array EnumDescriptor
  , service :: 6 := Array ServiceDescriptor
  , syntax :: 12 := String
  }

-- | A message's nested messages go as their bytes: a type can't hold itself.
type MessageDescriptor = Message
  { name :: 1 := String
  , field :: 2 := Array FieldDescriptor
  , nestedType :: 3 := Array Bytes
  , enumType :: 4 := Array EnumDescriptor
  , options :: 7 := Maybe (Message { mapEntry :: 7 := Boolean })
  , oneofDecl :: 8 := Array (Message { name :: 1 := String })
  }

type FieldDescriptor = Message
  { name :: 1 := String
  , number :: 3 := Int
  , label :: 4 := Int
  , fieldType :: 5 := Int
  , typeName :: 6 := String
  , oneofIndex :: 9 := Maybe Int
  , proto3Optional :: 17 := Boolean
  }

type EnumDescriptor = Message
  { name :: 1 := String
  , value :: 2 := Array (Message { name :: 1 := String, number :: 2 := Maybe Int })
  }

type ServiceDescriptor = Message
  { name :: 1 := String
  , method :: 2 := Array MethodDescriptor
  }

type MethodDescriptor = Message
  { name :: 1 := String
  , inputType :: 2 := String
  , outputType :: 3 := String
  , clientStreaming :: 5 := Boolean
  , serverStreaming :: 6 := Boolean
  }

type PlainField = { name :: String, number :: Int, label :: Int, fieldType :: Int, typeName :: String, oneofIndex :: Maybe Int, proto3Optional :: Boolean }

type PlainFile =
  { name :: String
  , package :: String
  , messageType :: Array PlainMessage
  , enumType :: Array PlainEnum
  , service :: Array { name :: String, method :: Array PlainMethod }
  , syntax :: String
  }

type PlainMethod = { name :: String, inputType :: String, outputType :: String, clientStreaming :: Boolean, serverStreaming :: Boolean }

type PlainEnum = { name :: String, value :: Array { name :: String, number :: Maybe Int } }

type PlainMessage =
  { name :: String
  , field :: Array PlainField
  , nestedType :: Array Bytes
  , enumType :: Array PlainEnum
  , options :: Maybe { mapEntry :: Boolean }
  , oneofDecl :: Array { name :: String }
  }

describeFile :: String -> ProtoFile -> PlainFile
describeFile fullName file =
  { name: fullName <> ".proto"
  , package: file.package # maybe "" identity
  , messageType: Array.mapMaybe messageOf file.declarations
  , enumType: Array.mapMaybe enumOf file.declarations
  , service: [ { name: file.serviceName, method: file.rpcs <#> describeRpc } ]
  , syntax: "proto3"
  }
  where
  describeRpc :: Rpc -> PlainMethod
  describeRpc rpc = { name: rpc.name, inputType: inPackage rpc.request, outputType: inPackage rpc.response, clientStreaming: rpc.clientStreams, serverStreaming: rpc.serverStreams }
  inPackage messageName = "." <> maybe "" (_ <> ".") file.package <> messageName

messageOf :: Declaration -> Maybe PlainMessage
messageOf = case _ of
  MessageDeclaration name nested members -> Just (describeMessage name nested members)
  EnumDeclaration _ _ -> Nothing

enumOf :: Declaration -> Maybe PlainEnum
enumOf = case _ of
  EnumDeclaration name constructors -> Just { name, value: Array.mapWithIndex (\number constructor -> { name: enumValueName name constructor, number: Just number }) constructors }
  MessageDeclaration _ _ _ -> Nothing

-- | A message's fields in the order of their numbers, a `oneof` each for its choices and then
-- | one for each optional field, as protoc has them, and a nested entry message for each map.
describeMessage :: String -> Array Declaration -> MessageShape -> PlainMessage
describeMessage name nested members =
  { name
  , field: fields
  , nestedType: (Array.mapMaybe messageOf nested <> mapEntries) <#> encode @MessageDescriptor
  , enumType: Array.mapMaybe enumOf nested
  , options: Nothing
  , oneofDecl: (choiceNames <> optionalNames) <#> \oneof -> { name: oneof }
  }
  where
  ordered = Array.sortWith firstNumber members
  choiceNames = ordered # Array.mapMaybe case _ of
    Choice choice _ -> Just (snakeCase choice)
    Single _ -> Nothing
  optionalFields = ordered >>= memberFields # Array.filter (\field -> field.cardinality == Optional)
  optionalNames = optionalFields <#> \field -> "_" <> snakeCase field.name
  fields = (choiceFields <> singles) # Array.sortWith _.number
  choiceFields = Array.filter isChoice ordered # Array.mapWithIndex withChoiceIndex # Array.concat
  isChoice = case _ of
    Choice _ _ -> true
    Single _ -> false
  withChoiceIndex index member = Array.sortWith _.number (memberFields member) <#> \field -> (describeField field) { oneofIndex = Just index }
  singles = ordered # Array.mapMaybe case _ of
    Single field -> Just (describeSingle field)
    Choice _ _ -> Nothing
  describeSingle field = case Array.findIndex (\optional -> optional.number == field.number) optionalFields of
    Just index -> (describeField field) { oneofIndex = Just (Array.length choiceNames + index), proto3Optional = true }
    Nothing -> describeField field
  mapEntries = ordered >>= memberFields # Array.mapMaybe \field -> case field.cardinality of
    Mapped key -> Just (mapEntry field key)
    _ -> Nothing

-- | The message protoc makes up for a map's entries: `CategoryTotalsEntry` for `categoryTotals`.
mapEntry :: FieldShape -> String -> PlainMessage
mapEntry field key =
  { name: entryName field
  , field:
      [ describeField { name: "key", number: 1, cardinality: Once, kind: Scalar key }
      , describeField { name: "value", number: 2, cardinality: Once, kind: field.kind } # _ { typeName = referenceTo field }
      ]
  , nestedType: []
  , enumType: []
  , options: Just { mapEntry: true }
  , oneofDecl: []
  }

entryName :: FieldShape -> String
entryName field = methodNameOf field.name <> "Entry"

describeField :: FieldShape -> PlainField
describeField field =
  { name: snakeCase field.name
  , number: field.number
  , label: if repeats then repeated else optional
  , fieldType: if mapped then message else typeNumber field.kind
  , typeName: if mapped then entryName field else referenceTo field
  , oneofIndex: Nothing
  , proto3Optional: false
  }
  where
  mapped = case field.cardinality of
    Mapped _ -> true
    _ -> false
  repeats = mapped || field.cardinality == Repeated
  optional = 1
  repeated = 3
  message = 11

-- | The name of a field's message or enum, which protoc looks for from the inside out.
referenceTo :: FieldShape -> String
referenceTo field = case field.kind of
  Scalar _ -> ""
  _ -> typeName field

-- | `FieldDescriptorProto.Type`.
typeNumber :: ValueKind -> Int
typeNumber = case _ of
  Nested _ _ -> 11
  Enumeration _ _ -> 14
  Scalar name -> scalarNumber name

scalarNumber :: String -> Int
scalarNumber = case _ of
  "double" -> 1
  "float" -> 2
  "int64" -> 3
  "uint64" -> 4
  "int32" -> 5
  "fixed64" -> 6
  "fixed32" -> 7
  "bool" -> 8
  "string" -> 9
  "bytes" -> 12
  "uint32" -> 13
  "sfixed32" -> 15
  "sfixed64" -> 16
  "sint32" -> 17
  "sint64" -> 18
  _ -> 0
