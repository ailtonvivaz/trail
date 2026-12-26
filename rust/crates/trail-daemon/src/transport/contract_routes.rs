//! The contract's REST operations and how a request path finds one.
//!
//! A path is split on `/` with empty parts dropped; each part matches a literal segment before a
//! `{parameter}` one. A request whose last part reaches a segment no operation ends at finds
//! nothing, even when another branch would have matched.

/// One operation of `Contracts/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ContractOperation {
    pub method: &'static str,
    pub path: &'static str,
    pub operation_id: &'static str,
    /// Its query items, in the contract's order.
    pub query: &'static [ContractQueryItem],
    /// It declares the `Trail-Confirm` header.
    pub confirms: bool,
    pub request_body: Option<ContractRequestBody>,
}

/// A query item an operation declares.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ContractQueryItem {
    pub name: &'static str,
    pub required: bool,
}

/// The body an operation reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ContractRequestBody {
    pub required: bool,
    /// The media types it may come in, in the contract's order.
    pub content_types: &'static [&'static str],
}

/// Every REST operation of the contract, in the contract's order.
pub const CONTRACT_OPERATIONS: &[ContractOperation] = include!(concat!(env!("OUT_DIR"), "/contract_operations.rs"));

#[derive(Debug, Clone, PartialEq, Eq)]
enum Segment {
    Literal(&'static str),
    Capture(&'static str),
}

impl Segment {
    fn parse(part: &'static str) -> Self {
        match part.strip_prefix('{').and_then(|rest| rest.strip_suffix('}')) {
            Some(name) => Self::Capture(name),
            None => Self::Literal(part),
        }
    }

    fn priority(&self) -> i8 {
        match self {
            Self::Literal(_) => 0,
            Self::Capture(_) => -3,
        }
    }

    fn matches(&self, component: &str) -> bool {
        match self {
            Self::Literal(literal) => *literal == component,
            Self::Capture(_) => true,
        }
    }
}

#[derive(Debug)]
struct Node {
    segment: Segment,
    children: Vec<Node>,
    operations: Vec<&'static ContractOperation>,
}

impl Node {
    fn new(segment: Segment) -> Self {
        Self { segment, children: Vec::new(), operations: Vec::new() }
    }

    fn sort(&mut self) {
        // A stable sort: segments of one priority keep the order they were added in.
        self.children.sort_by_key(|child| std::cmp::Reverse(child.segment.priority()));
        for child in &mut self.children {
            child.sort();
        }
    }
}

/// Finds the operation a request names.
#[derive(Debug)]
pub struct ContractRouter {
    root: Node,
}

impl ContractRouter {
    pub fn new(operations: &'static [ContractOperation]) -> Self {
        let mut root = Node::new(Segment::Literal(""));
        for operation in operations {
            let mut node = &mut root;
            for part in operation.path.split('/').filter(|part| !part.is_empty()) {
                let segment = Segment::parse(part);
                let index = match node.children.iter().position(|child| child.segment == segment) {
                    Some(index) => index,
                    None => {
                        node.children.push(Node::new(segment));
                        node.children.len() - 1
                    }
                };
                node = &mut node.children[index];
            }
            node.operations.push(operation);
        }
        root.sort();
        Self { root }
    }

    pub fn standard() -> Self {
        Self::new(CONTRACT_OPERATIONS)
    }

    /// The operation `method` and the raw `path` name; `None` answers 404.
    pub fn resolve(&self, method: &str, path: &str) -> Option<&'static ContractOperation> {
        self.route(method, path).map(|found| found.operation)
    }

    /// The operation `method` and the raw `path` name, with the parts of the path its
    /// `{parameters}` matched, as they came.
    pub fn route<'p>(&self, method: &str, path: &'p str) -> Option<ContractRoute<'p>> {
        let components: Vec<&'p str> = path.split('/').filter(|part| !part.is_empty()).collect();
        let (node, parameters) =
            if components.is_empty() { (&self.root, Vec::new()) } else { descend(&self.root.children, &components)? };
        let operation = node.operations.iter().copied().find(|operation| operation.method == method)?;
        Some(ContractRoute { operation, parameters })
    }
}

/// An operation a request found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContractRoute<'p> {
    pub operation: &'static ContractOperation,
    /// Each `{parameter}` with the raw part of the path it matched.
    pub parameters: Vec<(&'static str, &'p str)>,
}

type Descent<'a, 'p> = (&'a Node, Vec<(&'static str, &'p str)>);

fn descend<'a, 'p>(siblings: &'a [Node], components: &[&'p str]) -> Option<Descent<'a, 'p>> {
    let (first, rest) = components.split_first()?;
    let node = siblings.iter().find(|sibling| sibling.segment.matches(first))?;
    let (found, mut parameters) = if rest.is_empty() {
        (node, Vec::new())
    } else {
        (0..node.children.len()).find_map(|start| descend(&node.children[start..], rest))?
    };
    if let Segment::Capture(name) = node.segment {
        parameters.insert(0, (name, *first));
    }
    Some((found, parameters))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_contract_operation_is_found_at_its_own_path() {
        let router = ContractRouter::standard();
        assert!(CONTRACT_OPERATIONS.len() > 100);
        for operation in CONTRACT_OPERATIONS {
            let path = operation.path.replace("{id}", "license-1");
            assert_eq!(
                router.resolve(operation.method, &path),
                Some(operation),
                "{} {}",
                operation.method,
                operation.path
            );
        }
    }

    #[test]
    fn empty_parts_are_ignored_and_case_and_method_must_match() {
        let router = ContractRouter::standard();
        let health = router.resolve("GET", "/v0/health").map(|operation| operation.operation_id);
        assert_eq!(health, Some("getHealth"));
        assert_eq!(router.resolve("GET", "//v0///health/").map(|operation| operation.operation_id), Some("getHealth"));
        assert_eq!(router.resolve("GET", "/V0/health"), None);
        assert_eq!(router.resolve("HEAD", "/v0/health"), None);
        assert_eq!(router.resolve("get", "/v0/health"), None);
        assert_eq!(router.resolve("GET", "/v0"), None);
        assert_eq!(router.resolve("GET", "/"), None);
        assert_eq!(router.resolve("GET", "/v0/health%20"), None);
    }

    #[test]
    fn a_last_part_that_reaches_a_segment_without_operations_finds_nothing() {
        const fn operation(path: &'static str, operation_id: &'static str) -> ContractOperation {
            ContractOperation { method: "GET", path, operation_id, query: &[], confirms: false, request_body: None }
        }
        static OPERATIONS: &[ContractOperation] =
            &[operation("/a/{x}", "capture"), operation("/a/b/c", "deep"), operation("/a/b/{y}/d", "deeper")];
        let router = ContractRouter::new(OPERATIONS);
        assert_eq!(router.resolve("GET", "/a/b"), None);
        assert_eq!(router.resolve("GET", "/a/z").map(|operation| operation.operation_id), Some("capture"));
        assert_eq!(router.resolve("GET", "/a/b/c").map(|operation| operation.operation_id), Some("deep"));
        let deeper = router.route("GET", "/a/b/c%2F/d").unwrap();
        assert_eq!(deeper.operation.operation_id, "deeper");
        assert_eq!(deeper.parameters, vec![("y", "c%2F")]);
        assert_eq!(router.route("GET", "/a/z").unwrap().parameters, vec![("x", "z")]);
    }

    #[test]
    fn the_table_knows_what_each_operation_reads() {
        let router = ContractRouter::standard();
        let license = router.route("GET", "/v0/platform-setup-licenses/apache%2D2").unwrap();
        assert_eq!(license.operation.operation_id, "getPlatformSetupLicense");
        assert_eq!(license.operation.query, &[ContractQueryItem { name: "platform", required: true }]);
        assert_eq!(license.parameters, vec![("id", "apache%2D2")]);
        assert_eq!(license.operation.request_body, None);
        let remote = router.resolve("GET", "/v0/remote-access").unwrap();
        assert_eq!(remote.query, &[ContractQueryItem { name: "approver", required: false }]);
        let with_body: Vec<_> = CONTRACT_OPERATIONS.iter().filter_map(|operation| operation.request_body).collect();
        assert!(with_body.iter().all(|body| body.content_types == ["application/json"]));
        assert_eq!(with_body.iter().filter(|body| !body.required).count(), 1);
        assert!(CONTRACT_OPERATIONS.iter().any(|operation| operation.confirms));
    }
}
