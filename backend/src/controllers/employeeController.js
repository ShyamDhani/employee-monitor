const path = require('path');
const fs = require('fs');
const Employee = require('../models/Employee');
const Activity = require('../models/Activity');
const Alert = require('../models/Alert');
const Audio = require('../models/Audio');
const Location = require('../models/Location');
const Screenshot = require('../models/Screenshot');
const { disconnectEmployee } = require('../config/websocket');

exports.getEmployees = async (req, res) => {
  try {
    const { status, department, group, search } = req.query;
    const query = {};
    if (status) query.status = status;
    if (department) query.department = department;
    if (group) query.group = group;
    if (search) {
      query.$or = [
        { name: { $regex: search, $options: 'i' } },
        { email: { $regex: search, $options: 'i' } },
        { employeeId: { $regex: search, $options: 'i' } }
      ];
    }
    const employees = await Employee.find(query).sort({ name: 1 });
    const now = Date.now();
    for (const emp of employees) {
      if (!emp.name) emp.name = `Employee ${emp.employeeId}`;
      const isRecent = emp.lastSeen && (now - new Date(emp.lastSeen).getTime()) < 120000;
      if (emp.isOnline !== isRecent) {
        emp.isOnline = isRecent;
        await emp.save().catch(() => {});
      }
    }
    res.json({ success: true, count: employees.length, data: employees });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.getEmployee = async (req, res) => {
  try {
    const employee = await Employee.findOne({ employeeId: req.params.id });
    if (!employee) {
      return res.status(404).json({ success: false, message: 'Employee not found' });
    }
    res.json({ success: true, data: employee });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.registerEmployee = async (req, res) => {
  try {
    const { employee_id, name, email, department, group, device_info } = req.body;
    let employee = await Employee.findOne({ employeeId: employee_id });
    if (employee) {
      employee.lastSeen = new Date();
      if (device_info) employee.deviceInfo = device_info;
      await employee.save();
      return res.json({ success: true, data: employee });
    }
    employee = await Employee.create({
      employeeId: employee_id,
      name: name || `Employee ${employee_id}`,
      email,
      department,
      group,
      deviceInfo: device_info,
      createdBy: req.user?._id
    });
    res.status(201).json({ success: true, data: employee });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.updateEmployee = async (req, res) => {
  try {
    const employee = await Employee.findOneAndUpdate(
      { employeeId: req.params.id },
      req.body,
      { new: true }
    );
    if (!employee) {
      return res.status(404).json({ success: false, message: 'Employee not found' });
    }
    res.json({ success: true, data: employee });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.deleteEmployee = async (req, res) => {
  try {
    const employeeId = req.params.id;
    const employee = await Employee.findOne({ employeeId });
    if (!employee) {
      return res.status(404).json({ success: false, message: 'Employee not found' });
    }

    const screenshots = await Screenshot.find({ employeeId }).select('imageUrl');

    await Promise.all([
      Activity.deleteMany({ employeeId }),
      Alert.deleteMany({ employeeId }),
      Audio.deleteMany({ employeeId }),
      Location.deleteMany({ employeeId }),
      Screenshot.deleteMany({ employeeId }),
      Employee.deleteOne({ _id: employee._id })
    ]);

    const uploadsDir = path.resolve(__dirname, '../../uploads');
    const removeFile = (filePath) => {
      try {
        const resolved = path.resolve(filePath);
        if (resolved.startsWith(uploadsDir + path.sep) && fs.existsSync(resolved)) {
          fs.unlinkSync(resolved);
        }
      } catch (e) {
        console.warn('Failed to remove file:', filePath, e.message);
      }
    };
    const removeDir = (dirPath) => {
      try {
        const resolved = path.resolve(dirPath);
        if (resolved.startsWith(uploadsDir + path.sep) && fs.existsSync(resolved)) {
          fs.rmSync(resolved, { recursive: true, force: true });
        }
      } catch (e) {
        console.warn('Failed to remove directory:', dirPath, e.message);
      }
    };

    const screenshotsDir = path.join(uploadsDir, 'screenshots');
    for (const shot of screenshots) {
      if (shot.imageUrl) removeFile(path.join(screenshotsDir, path.basename(shot.imageUrl)));
    }
    if (fs.existsSync(screenshotsDir)) {
      const prefix = `${employeeId}_`;
      for (const name of fs.readdirSync(screenshotsDir)) {
        if (name.startsWith(prefix)) removeFile(path.join(screenshotsDir, name));
      }
    }

    const safeId = path.basename(employeeId);
    removeDir(path.join(uploadsDir, 'callrecordings', safeId));
    removeDir(path.join(uploadsDir, 'filemanager', safeId));
    removeDir(path.join(uploadsDir, 'filefiles', safeId));

    const io = req.app.get('io');
    disconnectEmployee(io, employeeId);

    res.json({ success: true, message: 'Device deleted', data: { employeeId } });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.updateEmployeeStatus = async (req, res) => {
  try {
    const { isOnline, lastSeen } = req.body;
    const employee = await Employee.findOne({ employeeId: req.params.id });
    if (!employee) {
      return res.status(404).json({ success: false, message: 'Employee not found' });
    }
    if (isOnline !== undefined) employee.isOnline = isOnline;
    if (lastSeen) employee.lastSeen = lastSeen;
    await employee.save();
    res.json({ success: true, data: employee });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};

exports.getDeviceConfig = async (req, res) => {
  try {
    const { device_id } = req.params;
    let employee = await Employee.findOne({ employeeId: device_id });
    if (!employee) {
      employee = await Employee.create({
        employeeId: device_id,
        name: `Employee ${device_id}`,
        deviceInfo: { autoRegistered: true, registeredAt: new Date() },
        status: 'active'
      });
    }
    employee.lastSeen = new Date();
    employee.isOnline = true;
    await employee.save();
    res.json({
      success: true,
      employee_id: employee.employeeId,
      name: employee.name,
      status: employee.status || 'active',
      settings: {
        screenshot_interval_ms: 30000,
        activity_check_interval_ms: 10000,
        enabled: true
      }
    });
  } catch (error) {
    res.status(500).json({ success: false, message: error.message });
  }
};
