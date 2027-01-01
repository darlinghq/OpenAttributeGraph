//
//  OAGSubgraph.h
//  OpenAttributeGraphCxx

#ifndef OAGSubgraph_h
#define OAGSubgraph_h

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGAttributeFlags.h>
#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGTreeElement.h>
#include <OpenAttributeGraph/OAGUniqueID.h>
#include <OpenAttributeGraph/Private/CFRuntime.h>

OAG_ASSUME_NONNULL_BEGIN

OAG_IMPLICIT_BRIDGING_ENABLED

// MARK: - Exported C functions

OAG_EXTERN_C_BEGIN

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
CFTypeID OAGSubgraphGetTypeID(void) OAG_SWIFT_NAME(getter:OAGSubgraphRef.typeID());

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGSubgraphRef OAGSubgraphCreate(OAGGraphRef cf_graph) OAG_SWIFT_NAME(OAGSubgraphRef.init(graph:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGSubgraphRef OAGSubgraphCreate2(OAGGraphRef cf_graph, OAGAttribute attribute) OAG_SWIFT_NAME(OAGSubgraphRef.init(graph:attribute:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGSubgraphRef OAGSubgraphGetCurrent(void) OAG_SWIFT_NAME(getter:OAGSubgraphRef.current());

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphSetCurrent(_Nullable OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(setter:OAGSubgraphRef.current(_:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGGraphContextRef OAGSubgraphGetCurrentGraphContext(void) OAG_SWIFT_NAME(getter:OAGSubgraphRef.currentGraphContext());

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphInvalidate(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(OAGSubgraphRef.invalidate(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGSubgraphIsValid(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.isValid(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGGraphRef OAGSubgraphGetGraph(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.graph(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphAddChild(OAGSubgraphRef parent, OAGSubgraphRef child) OAG_SWIFT_NAME(OAGSubgraphRef.addChild(self:_:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphAddChild2(OAGSubgraphRef parent, OAGSubgraphRef child, uint8_t tag) OAG_SWIFT_NAME(OAGSubgraphRef.addChild(self:_:tag:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphRemoveChild(OAGSubgraphRef parent, OAGSubgraphRef child) OAG_SWIFT_NAME(OAGSubgraphRef.removeChild(self:_:));

// A number the subgraph keeps for its owner, 0 at first.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGSubgraphGetIndex(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.index(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphSetIndex(OAGSubgraphRef cf_subgraph, uint32_t index) OAG_SWIFT_NAME(setter:OAGSubgraphRef.index(self:_:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGSubgraphRef OAGSubgraphGetChild(OAGSubgraphRef cf_subgraph, uint32_t index, uint8_t *_Nullable tag_out) OAG_SWIFT_NAME(OAGSubgraphRef.child(self:at:tag:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGSubgraphGetChildCount(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.childCount(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGSubgraphRef OAGSubgraphGetParent(OAGSubgraphRef cf_subgraph, int64_t index) OAG_SWIFT_NAME(OAGSubgraphRef.parent(self:at:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint64_t OAGSubgraphGetParentCount(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.parentCount(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGSubgraphIsAncestor(OAGSubgraphRef cf_subgraph, OAGSubgraphRef other) OAG_SWIFT_NAME(OAGSubgraphRef.isAncestor(self:of:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGSubgraphIntersects(OAGSubgraphRef subgraph, OAGAttributeFlags flags) OAG_SWIFT_NAME(OAGSubgraphRef.intersects(self:flags:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphApply(OAGSubgraphRef cf_subgraph,
                     OAGAttributeFlags flags,
                     const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute attribute) OAG_SWIFT_CC(swift),
                     const void * _Nullable context);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphUpdate(OAGSubgraphRef cf_subgraph, OAGAttributeFlags flags) OAG_SWIFT_NAME(OAGSubgraphRef.update(self:flags:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGSubgraphIsDirty(OAGSubgraphRef cf_subgraph, OAGAttributeFlags flags) OAG_SWIFT_NAME(OAGSubgraphRef.isDirty(self:flags:));

typedef long OAGObserverID OAG_SWIFT_NAME(ObserverID);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGObserverID OAGSubgraphAddObserver(OAGSubgraphRef cf_subgraph,
                           const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                           const void * _Nullable context);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphRemoveObserver(OAGSubgraphRef cf_subgraph, OAGObserverID observerID) OAG_SWIFT_NAME(OAGSubgraphRef.removeObserver(self:_:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGSubgraphShouldRecordTree(void) OAG_SWIFT_NAME(getter:OAGSubgraphRef.shouldRecordTree());

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphSetShouldRecordTree(void) OAG_SWIFT_NAME(OAGSubgraphRef.setShouldRecordTree());

// Begin and end work on the tree of the current subgraph, and do nothing without one. They do not look at
// OAGSubgraphShouldRecordTree, which decides whether a new subgraph starts with an element. End ignores its attribute.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphBeginTreeElement(OAGAttribute attribute, OAGTypeID type, uint32_t flags);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphAddTreeValue(OAGAttribute attribute, OAGTypeID type, const char * _Nullable key, uint32_t flags);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphEndTreeElement(OAGAttribute attribute);

// Sets the attribute of the current element of the subgraph, which OAGSubgraphCreate2 does with its own.
// OAGAttributeNil clears it. Nothing happens while an element is open, where Apple's framework crashes.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGSubgraphSetTreeOwner(OAGSubgraphRef cf_subgraph, OAGAttribute owner) OAG_SWIFT_NAME(OAGSubgraphRef.setTreeOwner(self:_:));

// The current element of the subgraph, so one that is begun and not ended yet. Null without one, and once the
// subgraph is destroyed.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGSubgraphGetTreeRoot(OAGSubgraphRef cf_subgraph) OAG_SWIFT_NAME(getter:OAGSubgraphRef.treeRoot(self:));

OAG_EXTERN_C_END

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGSubgraph_h */
