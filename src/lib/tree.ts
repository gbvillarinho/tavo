import type { CollectionView, NodeView } from "../mygo";

/** The folder holding `id` (null at the top level), or undefined when it isn't in the tree. */
export function parentOf(nodes: NodeView[], id: string, parent: string | null = null): string | null | undefined {
  for (const node of nodes) {
    if (node.id === id) return parent;
    if (node.children) {
      const found = parentOf(node.children, id, node.id);
      if (found !== undefined) return found;
    }
  }
  return undefined;
}

export function findNode(nodes: NodeView[], id: string): NodeView | undefined {
  for (const node of nodes) {
    if (node.id === id) return node;
    const found = node.children && findNode(node.children, id);
    if (found) return found;
  }
  return undefined;
}

/** The folders of a collection in tree order, with their depth, for choosing a destination. */
export function folders(nodes: NodeView[], depth = 0): { node: NodeView; depth: number }[] {
  return nodes.flatMap((node) => (node.folder ? [{ node, depth }, ...folders(node.children ?? [], depth + 1)] : []));
}

export function firstRequest(nodes: NodeView[]): NodeView | undefined {
  for (const node of nodes) {
    if (!node.folder) return node;
    const found = firstRequest(node.children ?? []);
    if (found) return found;
  }
  return undefined;
}

export function collectionOf(collections: CollectionView[], id?: string) {
  return id ? collections.find((c) => c.id === id) : undefined;
}
