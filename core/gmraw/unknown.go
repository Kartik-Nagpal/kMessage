package gmraw

import (
	"fmt"

	"google.golang.org/protobuf/reflect/protoreflect"
)

func collectUnknown(m protoreflect.Message, prefix string, o Options, out *[]Field) {
	if u := m.GetUnknown(); len(u) > 0 {
		walk(u, prefix, o, out, 0)
	}
	m.Range(func(fd protoreflect.FieldDescriptor, v protoreflect.Value) bool {
		if fd.Message() == nil || fd.IsMap() {
			return true
		}
		if fd.IsList() {
			l := v.List()
			for i := 0; i < l.Len(); i++ {
				collectUnknown(l.Get(i).Message(), fmt.Sprintf("%s%d[%d].", prefix, fd.Number(), i), o, out)
			}
			return true
		}
		collectUnknown(v.Message(), fmt.Sprintf("%s%d.", prefix, fd.Number()), o, out)
		return true
	})
}
