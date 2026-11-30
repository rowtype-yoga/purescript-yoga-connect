package ffi

import (
	"errors"
	"fmt"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/reflect/protoreflect"
	"google.golang.org/protobuf/reflect/protoregistry"
	"google.golang.org/protobuf/types/descriptorpb"
	"google.golang.org/protobuf/types/dynamicpb"
)

// methodMessages are a method's request and response types, which protojson reads and writes.
type methodMessages struct {
	request  protoreflect.MessageDescriptor
	response protoreflect.MessageDescriptor
}

// DescribeImpl learns the messages of each method of the services in an encoded
// FileDescriptorProto, so that their routes answer JSON. It runs before the server listens.
func DescribeImpl[R any](failed func(string) R, described R, descriptor []byte, s *server) R {
	file := new(descriptorpb.FileDescriptorProto)
	if err := proto.Unmarshal(descriptor, file); err != nil {
		return failed(err.Error())
	}
	services, err := protodesc.NewFile(file, new(protoregistry.Files))
	if err != nil {
		return failed(err.Error())
	}
	for serviceIndex := range services.Services().Len() {
		service := services.Services().Get(serviceIndex)
		for methodIndex := range service.Methods().Len() {
			method := service.Methods().Get(methodIndex)
			s.messages["/"+string(service.FullName())+"/"+string(method.Name())] = methodMessages{request: method.Input(), response: method.Output()}
		}
	}
	return described
}

// jsonFor reads and writes JSON, application/json and application/grpc+json, for a route: it
// turns a request into the protocol buffer bytes the PureScript codecs decode, and their bytes
// into the response, through the method's messages.
func (s *server) jsonFor(procedure string) connect.Option {
	return connect.WithCodec(jsonCodec{server: s, procedure: procedure})
}

type jsonCodec struct {
	server    *server
	procedure string
}

func (jsonCodec) Name() string { return "json" }

// Marshal writes a response as protojson does by default, which is what connect-go's own JSON
// codec does: lowerCamelCase names, enums by name, 64-bit integers as strings, maps as objects.
func (codec jsonCodec) Marshal(message any) ([]byte, error) {
	raw, ok := message.(*[]byte)
	if !ok {
		return protojson.Marshal(message.(proto.Message))
	}
	messages, err := codec.messages()
	if err != nil {
		return nil, err
	}
	response := dynamicpb.NewMessage(messages.response)
	if err := proto.Unmarshal(*raw, response); err != nil {
		return nil, err
	}
	return protojson.Marshal(response)
}

// Unmarshal reads a request as connect-go's own JSON codec does, skipping fields it doesn't know.
func (codec jsonCodec) Unmarshal(data []byte, message any) error {
	if len(data) == 0 {
		return errors.New("zero-length payload is not a valid JSON object")
	}
	reading := protojson.UnmarshalOptions{DiscardUnknown: true}
	raw, ok := message.(*[]byte)
	if !ok {
		return reading.Unmarshal(data, message.(proto.Message))
	}
	messages, err := codec.messages()
	if err != nil {
		return err
	}
	request := dynamicpb.NewMessage(messages.request)
	if err := reading.Unmarshal(data, request); err != nil {
		return fmt.Errorf("unmarshal into %s: %w", messages.request.FullName(), err)
	}
	*raw, err = proto.Marshal(request)
	return err
}

func (codec jsonCodec) messages() (methodMessages, error) {
	messages, ok := codec.server.messages[codec.procedure]
	if !ok {
		return messages, errors.New("JSON needs the messages of " + codec.procedure + ": registerService describes them, or Server.describe")
	}
	return messages, nil
}
