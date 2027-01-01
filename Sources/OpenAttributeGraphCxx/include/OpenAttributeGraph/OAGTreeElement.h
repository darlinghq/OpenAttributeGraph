//
//  OAGTreeElement.h
//  OpenAttributeGraphCxx

#ifndef OAGTreeElement_h
#define OAGTreeElement_h

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGTypeID.h>

OAG_ASSUME_NONNULL_BEGIN

OAG_IMPLICIT_BRIDGING_ENABLED

// A handle of a record in the tree of a subgraph (OAGSubgraphGetTreeRoot). It is a number, never reused and never
// dereferenced: once its record is gone it reads as an empty one, where Apple's framework leaves it dangling.
typedef const struct OAGTreeElementStorage * OAGTreeElement OAG_SWIFT_STRUCT OAG_SWIFT_NAME(TreeElement);
typedef const struct OAGTreeValueStorage * OAGTreeValue OAG_SWIFT_STRUCT OAG_SWIFT_NAME(TreeValue);

// Own children there were when it was made, newest first, then first elements of subgraphs of the graph owned by one of
// its attributes and with nothing open, newest subgraph first, those attached since too. They have no parent.
typedef struct {
    OAGTreeElement _Nullable element;
    uint64_t last;
    // Unused: the struct is larger than 16 bytes, so that it is returned through memory as on macOS.
    uint64_t reserved;
} OAGTreeElementChildIterator OAG_SWIFT_NAME(TreeElementChildIterator);

// Lists the attributes oldest first, also those added while it is in use, after it has returned OAGAttributeNil too.
typedef struct {
    OAGTreeElement _Nullable element;
    uint64_t next;
} OAGTreeElementNodeIterator OAG_SWIFT_NAME(TreeElementNodeIterator);

// Lists the values there were when it was made, the newest first.
typedef struct {
    OAGTreeElement _Nullable element;
    uintptr_t remaining;
} OAGTreeElementValueIterator OAG_SWIFT_NAME(TreeElementValueIterator);

OAG_EXTERN_C_BEGIN

// OAGAttributeNil if it has none.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeElementGetValue(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement._value(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTypeID OAGTreeElementGetType(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.type(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGTreeElementGetFlags(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.flags(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetParent(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.parent(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementChildIterator OAGTreeElementMakeChildIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.children(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetNextChild(OAGTreeElementChildIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementChildIterator.next(self:));

// Gave the same list as OAGTreeElementGetNextChild in every case measured.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetNextChild2(OAGTreeElementChildIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementChildIterator._nextLocal(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementNodeIterator OAGTreeElementMakeNodeIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.nodes(self:));

// OAGAttributeNil at the end.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeElementGetNextNode(OAGTreeElementNodeIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementNodeIterator._next(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementValueIterator OAGTreeElementMakeValueIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.values(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeValue OAGTreeElementGetNextValue(OAGTreeElementValueIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementValueIterator.next(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTypeID OAGTreeValueGetType(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.type(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeValueGetValue(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.value(self:));

// A copy of the key, which lives as long as the record.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
const char * _Nullable OAGTreeValueGetKey(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.key(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGTreeValueGetFlags(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.flags(self:));

OAG_EXTERN_C_END

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGTreeElement_h */
