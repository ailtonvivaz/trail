extension DesktopApplicationInventory {
    var pickerApplications: [DesktopApplication] {
        applications.filter { !$0.isSystem }
    }
}
